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
	custom_drawings: []Custom_Drawing,
	paragraph_spacings: []dagda.Paragraph_Spacing,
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

	defer sdl.DestroySurface(surface)
	local_tables := tables
	if callback_host != nil && callback_host.app.disable_smooth_text { local_tables.disable_smooth_text = true }
	embedded := embed_surface(surface, size, canvas, user_data, local_tables)
	if embedded == nil { return nil, false }
	defer embed_destroy(embedded)
	h := &embedded.host
	prev := callback_host
	callback_host = h
	defer callback_host = prev
	if !host_rebuild_frame(h) { return nil, false }
	return host_capture_png(h, {width=int(surface.w), height=int(surface.h)}, allocator)
}
