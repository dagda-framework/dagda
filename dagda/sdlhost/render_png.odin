package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Off-screen canvas rendering (#288): render one app-supplied canvas to
// PNG at a chosen logical size and output scale, windowless, while a
// live window in the same process keeps running.
//
//	sdlhost.render_png(canvas_proc, user_data, size, tables, scale, allocator)
//
// The frame is painted on an SDL surface with the software renderer —
// no helper window, no display server, and no SDL subsystem is
// initialized or shut down by this call: surface software rendering
// needs none, so all caller-owned process state (initialized
// subsystems, hints, the live window) is preserved exactly. Fonts, the image
// cache and every host table live and die inside the call on a fresh
// internal Host, so app code never touches Host internals and the live
// window keeps its renderer, cursor, focus and IME state. Call it on
// the host (UI) thread, like the canvas builder it invokes. The
// returned PNG bytes are owned by allocator; free them with
// delete(png, allocator).

// Render_Png_Tables holds the same borrowed tables App takes for
// drawing. Borrowed for the call only: keep the backing arrays valid
// until render_png returns (entries are refreshed by the caller, never
// from another thread, as with App itself).
Render_Png_Tables :: struct {
	graphics:            []Graphic,
	paths:               []Element_Path,
	gradients:           []dagda.Element_Gradient,
	text_paths:          []Text_Path_Entry,
	images:              []Image_Source,
	label_styles:        []dagda.Label_Style_Entry,
	button_styles:       []dagda.Button_Style_Entry,
	toggle_buttons:      []dagda.Toggle_Button,
	styled_texts:        []dagda.Styled_Text_Entry,
	paragraph_indents:   []dagda.Paragraph_Indent,
	paragraph_tab_stops: []dagda.Paragraph_Tabs,
	font_families:       []Font_Family,
	// The app's canvas sheet/label colour defaults and per-element
	// registered font families, exactly as App takes them; an export
	// that dropped them would paint different pixels from the window.
	palette:             ^dagda.Palette,
	text_families:       []dagda.Text_Family_Entry,
	rotations:           []dagda.Element_Rotation,
	scroll_containers:   []dagda.Scroll_Container,
	wrap_text_targets:   []dagda.Object_Id,
	disable_smooth_text: bool,
}

// RENDER_PNG_MAX_PIXELS bounds one output dimension before any
// narrowing conversion or multiplication can overflow.
RENDER_PNG_MAX_PIXELS :: 32767

render_png :: proc(
	canvas: proc(user_data: rawptr) -> dagda.Canvas,
	user_data: rawptr,
	size: dagda.Size,
	tables: Render_Png_Tables,
	scale: f32 = 1,
	allocator := context.allocator,
) -> (png: []u8, ok: bool) {
	if canvas == nil || !(size.width > 0) || !(size.height > 0) ||
		math.is_nan(size.width) || math.is_nan(size.height) ||
		math.is_inf(size.width) || math.is_inf(size.height) {
		return nil, false
	}
	out_scale := scale == 0 ? f32(1) : scale
	if !(out_scale > 0) || math.is_nan(out_scale) || math.is_inf(out_scale) {
		return nil, false
	}
	// Validate dimensions in f32 before any narrowing conversion:
	// the products and the rounded results must fit the surface.
	out_w_f := size.width * out_scale
	out_h_f := size.height * out_scale
	if !(out_w_f > 0) || !(out_h_f > 0) ||
		math.is_inf(out_w_f) || math.is_inf(out_h_f) ||
		out_w_f > RENDER_PNG_MAX_PIXELS || out_h_f > RENDER_PNG_MAX_PIXELS ||
		size.width > RENDER_PNG_MAX_PIXELS || size.height > RENDER_PNG_MAX_PIXELS {
		return nil, false
	}
	out_w := max(1, int(math.round(out_w_f)))
	out_h := max(1, int(math.round(out_h_f)))

	// No SDL_Init / SDL_Quit here at all (see the header comment).
	surface := sdl.CreateSurface(c.int(out_w), c.int(out_h), .RGBA32)
	if surface == nil {
		fmt.eprintf("render_png: SDL_CreateSurface failed: %s\n", sdl.GetError())
		return nil, false
	}

	h: Host
	// Scope host-thread callbacks to this private host for the whole
	// call. dispatch_host identifies the export during rebuild/draw,
	// but focus helpers and the builder scope key off callback_host:
	// left untouched, a canvas builder running here could read or
	// queue focus changes on the caller's live editor. Restore the
	// outer host on every exit (like the multiwindow routing does).
	prev_callback_host := callback_host
	callback_host = &h
	defer callback_host = prev_callback_host
	disable_smooth := tables.disable_smooth_text || (prev_callback_host != nil && prev_callback_host.app.disable_smooth_text)
	h.viewport = size
	h.app = App{
		title = "dagda-render", width = i32(size.width), height = i32(size.height),
		user_data = user_data, canvas = canvas,
		graphics = tables.graphics,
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
		font_families = tables.font_families,
		palette = tables.palette,
		text_families = tables.text_families,
		rotations = tables.rotations,
		scroll_containers = tables.scroll_containers,
		wrap_text_targets = tables.wrap_text_targets,
		disable_dirty_regions = true,
		disable_smooth_text = disable_smooth,
	}
	deterministic := appearance_is_headless_driver(string(sdl.GetCurrentVideoDriver()))
	if !font_init_ex(&h.font, appearance_use_system_fonts(deterministic), lazy = true) {
		sdl.DestroySurface(surface)
		return nil, false
	}
	if h.app.disable_smooth_text {
		h.font.legacy_text = true
	}
	defer font_destroy(&h.font)

	h.renderer = sdl.CreateSoftwareRenderer(surface)
	if h.renderer == nil {
		fmt.eprintf("render_png: SDL_CreateSoftwareRenderer failed: %s\n", sdl.GetError())
		sdl.DestroySurface(surface)
		return nil, false
	}
	host_init_window_resources(&h, false)
	// The surface is registered for destruction before the host
	// teardown so (LIFO) the renderer dies first and the surface last.
	defer sdl.DestroySurface(surface)
	defer host_destroy_window_resources(&h)

	appearance_init(&h, deterministic)
	if !host_rebuild_frame(&h) {
		return nil, false
	}
	// No editor state exists in this host (nothing focused, composing
	// or hovered), so the capture has no focus ring, caret, IME,
	// tooltip or menu chrome.
	return host_capture_png(&h, {width = out_w, height = out_h}, allocator)
}
