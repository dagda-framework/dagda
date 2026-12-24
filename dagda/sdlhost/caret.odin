package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Set individual colors to override the field palette. Omitted accents are
// derived from the committed text and the focused field background.
Editing_Colors :: struct {
	text, background, caret, selection, preedit_background, focus_border, border: Maybe(sdl.Color),
}

Field_Editing_Colors :: struct {
	id:                       dagda.Object_Id,
	text, background, border: Maybe(sdl.Color),
	// The field's edge while the pointer is over it and it is not focused,
	// appended last. nil keeps border.
	hover_border: Maybe(sdl.Color),
}

Editing_Palette :: struct {
	text, background, caret, selection, preedit_background, focus_border, border: sdl.Color,
}

@(private = "package")
Editing_Draw_Palette :: struct {
	using palette: Editing_Palette,
	preedit_text, preedit_underline: sdl.Color,
	field_override: bool,
	hover_border: Maybe(sdl.Color), // Field_Editing_Colors.hover_border
}

// Prefer the app's ink when readable. Otherwise use the higher-contrast
// opaque black or white, based on relative sRGB luminance.
@(private = "package")
editing_ink :: proc(preferred, background: sdl.Color) -> sdl.Color {
	luminance :: proc(c: sdl.Color) -> f64 {
		linear :: proc(byte: u8) -> f64 {
			s := f64(byte) / 255
			return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
		}
		return 0.2126*linear(c.r) + 0.7152*linear(c.g) + 0.0722*linear(c.b)
	}
	ink := preferred
	ink.a = 255
	a, b := luminance(ink) + 0.05, luminance(background) + 0.05
	if max(a, b) >= 4.5 * min(a, b) { return ink }
	return b / 0.05 > 1.05 / b ? sdl.Color{0, 0, 0, 255} : sdl.Color{255, 255, 255, 255}
}

// host_editing_colors is App.editing_colors with any unset colour taken from
// App.palette's field colours, so a theme reaches fields the app did not
// colour itself.
@(private = "package")
host_editing_colors :: proc(h: ^Host) -> Editing_Colors {
	c := h.app.editing_colors
	p := host_palette(h)
	pick :: proc(have: Maybe(sdl.Color), from: Maybe(dagda.Color)) -> Maybe(sdl.Color) {
		if have != nil {
			return have
		}
		if v, ok := from.?; ok {
			return sdl.Color{v.r, v.g, v.b, v.a}
		}
		return nil
	}
	c.text = pick(c.text, p.field_text)
	c.background = pick(c.background, p.field_background)
	c.caret = pick(c.caret, p.field_caret)
	c.selection = pick(c.selection, p.field_selection)
	c.focus_border = pick(c.focus_border, p.field_focus_border)
	c.border = pick(c.border, p.label_border)
	return c
}

editing_palette :: proc(colors: Editing_Colors, text, background: sdl.Color) -> Editing_Palette {
	return editing_field_palette(colors, text, background, {}).palette
}

@(private = "package")
editing_field_palette :: proc(colors: Editing_Colors, text, background: sdl.Color, field: Field_Editing_Colors) -> Editing_Draw_Palette {
	mix :: proc(a, b: sdl.Color, percent: u32) -> sdl.Color {
		channel :: proc(x, y: u8, p: u32) -> u8 {
			return u8((u32(x)*(100-p) + u32(y)*p + 50)/100)
		}
		return {channel(a.r, b.r, percent), channel(a.g, b.g, percent), channel(a.b, b.b, percent), 255}
	}
	custom := field.text != nil || field.background != nil
	fg := field.text.? or_else (colors.text.? or_else text)
	bg := field.background.? or_else (colors.background.? or_else background)
	ink := fg
	if custom { ink = editing_ink(fg, bg) }
	preedit_bg := colors.preedit_background.? or_else mix(bg, ink, 20)
	preedit_text := sdl.Color{255, 244, 196, 255}
	preedit_underline := sdl.Color{255, 206, 84, 255}
	if custom {
		preedit_text = editing_ink(fg, preedit_bg)
		preedit_underline = preedit_text
	}
	return {
		palette = {
			text               = fg,
			background         = bg,
			caret              = colors.caret.? or_else ink,
			selection          = colors.selection.? or_else mix(bg, ink, 40),
			preedit_background = preedit_bg,
			focus_border       = colors.focus_border.? or_else mix(bg, ink, 65),
			border             = field.border.? or_else (colors.border.? or_else sdl.Color{56, 65, 84, 255}),
		},
		preedit_text       = preedit_text,
		preedit_underline  = preedit_underline,
		field_override     = custom,
		hover_border       = field.hover_border,
	}
}

// Draw a contiguous run at its original baseline. Only split the run when
// the highlight would hide its ink; offsets are relative to this run.
@(private = "package")
editing_draw_run :: proc(
	font: ^Font, r: ^sdl.Renderer, text: string, x, baseline, px: f32,
	style: Run_Face, color: sdl.Color, palette: Editing_Draw_Palette,
	sel_start, sel_end: int, scale_x, scale_y: f32, device_baseline := false,
) {
	start, end := clamp(sel_start, 0, len(text)), clamp(sel_end, 0, len(text))
	if palette.field_override && start < end {
		selected := editing_ink(color, palette.selection)
		if selected != color {
			ranges := [1]Color_Range{{start, end, selected}}
			text_draw_colored(font, r, text, x, baseline, px, style, color, ranges[:], scale_x, scale_y, device_baseline = device_baseline)
			return
		}
	}
	font_draw_text_baseline_face(font, r, text, x, baseline, px, style, color, scale_x, scale_y, device_baseline = device_baseline)
}

// editing_draw_shaped_run is editing_draw_run for a run already shaped in its
// paragraph context (styled text): selected clusters take the selection ink.
@(private = "package")
editing_draw_shaped_run :: proc(
	font: ^Font, r: ^sdl.Renderer, line: ^Shaped_Line, x, baseline: f32,
	color: sdl.Color, palette: Editing_Draw_Palette, sel_start, sel_end: int, scale_x, scale_y: f32, device_baseline := false,
) {
	start, end := clamp(sel_start, 0, len(line.text)), clamp(sel_end, 0, len(line.text))
	if palette.field_override && start < end {
		selected := editing_ink(color, palette.selection)
		if selected != color {
			ranges := [1]Color_Range{{start, end, selected}}
			_ = shaped_draw(font, r, line, x, baseline, color, scale_x, scale_y, ranges[:], device_baseline)
			return
		}
	}
	_ = shaped_draw(font, r, line, x, baseline, color, scale_x, scale_y, device_baseline = device_baseline)
}

// editing_draw_selection fills the selection highlight of bytes [a, b) of
// one line drawn at x: one rectangle per visual span (bidirectional text can
// split a logical selection). extra_w widens the visually last span (a
// selected newline).
@(private = "package")
editing_draw_selection :: proc(
	font: ^Font, r: ^sdl.Renderer, text: string, a, b: int, x, y, px, h, extra_w: f32,
	palette: Editing_Draw_Palette, scale_x, scale_y: f32, rclip: Rounded_Clip = {},
) {
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	text_spans(font, text, px, {}, a, b, &spans)
	if extra_w > 0 {
		end_x := text_caret_x(font, text, px, {}, len(text))
		append(&spans, Shaped_Span{end_x, end_x + extra_w})
	}
	if !rclip.active {
		set_edit_color(r, palette.selection)
		for sp in spans {
			if sp.x1 > sp.x0 {
				rect := scale_frect(sdl.FRect{x = x + sp.x0, y = y - 3, w = sp.x1 - sp.x0, h = h}, scale_x, scale_y)
				fill_rect_snapped(r, rect)
			}
		}
		return
	}
	for sp in spans {
		if sp.x1 > sp.x0 {
			rect := scale_frect(sdl.FRect{x = x + sp.x0, y = y - 3, w = sp.x1 - sp.x0, h = h}, scale_x, scale_y)
			field_fill_rect_clipped(r, rect, palette.selection, rclip)
		}
	}
}

// editing_draw_preedit_line paints a line whose bytes [pre_start,
// pre_start + pre_len) are the preedit: its background and underline per
// visual span, then the whole line shaped once (so the preedit joins its
// neighbours) with the preedit clusters in the preedit color.
@(private = "package")
editing_draw_preedit_line :: proc(
	font: ^Font, r: ^sdl.Renderer, display: string, pre_start, pre_len: int, x, y, px, h: f32,
	palette: Editing_Draw_Palette, scale_x, scale_y: f32, rclip: Rounded_Clip = {}, base_clip: sdl.Rect = {}, device_baseline := false,
) {
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	text_spans(font, display, px, {}, pre_start, pre_start + pre_len, &spans)
	if len(spans) == 0 {
		cx := text_caret_x(font, display, px, {}, pre_start)
		append(&spans, Shaped_Span{cx, cx})
	}
	for sp in spans {
		bg := scale_frect(sdl.FRect{x = x + sp.x0 - 2, y = y - 3, w = max(sp.x1 - sp.x0 + 4, 6), h = h}, scale_x, scale_y)
		field_fill_rect_clipped(r, bg, palette.preedit_background, rclip)
	}
	for sp in spans {
		ul := scale_frect(sdl.FRect{x = x + sp.x0, y = y + px + 2, w = max(sp.x1 - sp.x0, 6), h = 2}, scale_x, scale_y)
		field_fill_rect_clipped(r, ul, palette.preedit_underline, rclip)
	}
	if len(display) > 0 {
		ranges := [1]Color_Range{{pre_start, pre_start + pre_len, palette.preedit_text}}
		baseline := y + font_ascender_face(font, px, {})
		if rclip.active {
			clips := make([dynamic]sdl.Rect, 0, 16, context.temp_allocator)
			defer delete(clips)
			y0 := c.int(math.floor((y - px * 0.5) * scale_y))
			y1 := c.int(math.ceil((y + px * 1.5) * scale_y))
			if field_rounded_clip_regions(rclip, base_clip, y0, y1, &clips) {
				for clip in clips {
					cl := clip
					_ = sdl.SetRenderClipRect(r, &cl)
					text_draw_colored(font, r, display, x, baseline, px, {}, palette.text, ranges[:], scale_x, scale_y, device_baseline)
				}
				restore := base_clip
				_ = sdl.SetRenderClipRect(r, &restore)
				return
			}
		}
		text_draw_colored(font, r, display, x, baseline, px, {}, palette.text, ranges[:], scale_x, scale_y, device_baseline)
	}
}

Caret_Blink :: struct {
	on_ms, off_ms, reset_ms: u64,
	unfocused, hidden: bool,
}

caret_blink_init :: proc(window: ^sdl.Window) -> Caret_Blink {
	return caret_blink_init_at(window, sdl.GetTicks())
}

caret_blink_init_at :: proc(window: ^sdl.Window, now: u64) -> Caret_Blink {
	b := Caret_Blink{reset_ms = now, unfocused = .INPUT_FOCUS not_in sdl.GetWindowFlags(window)}
	if string(sdl.GetEnvironmentVariable(sdl.GetEnvironment(), "DAGDA_CARET_BLINK")) != "0" {
		b.on_ms, b.off_ms = platform_caret_period()
	}
	b.hidden = b.unfocused
	return b
}

// The host supplies monotonic milliseconds. Zero periods mean steady.
// Only phase transitions dirty the renderer; neither timer nor focus needs
// a new semantic frame.
caret_blink_tick :: proc(b: ^Caret_Blink, now: u64) -> bool {
	elapsed := now - b.reset_ms
	hidden := b.unfocused || (elapsed < 10_000 && b.on_ms > 0 && b.off_ms > 0 &&
	                          elapsed % (b.on_ms + b.off_ms) >= b.on_ms)
	changed := b.hidden != hidden
	b.hidden = hidden
	return changed
}

caret_blink_event :: proc(b: ^Caret_Blink, ev: ^sdl.Event, selecting: bool, now: u64) -> bool {
	#partial switch ev.type {
	case .WINDOW_FOCUS_LOST: b.unfocused = true
	case .WINDOW_FOCUS_GAINED: b.unfocused = false
	case .KEY_DOWN, .TEXT_EDITING, .TEXT_INPUT:
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		if ev.button.button != sdl.BUTTON_LEFT { return false }
	case .MOUSE_MOTION:
		if !selecting { return false }
	case: return false
	}
	b.reset_ms = now
	return caret_blink_tick(b, now)
}

set_edit_color :: proc(r: ^sdl.Renderer, color: sdl.Color) {
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
}

// fill_rect_with_alpha fills rect with color, composited over what is already
// drawn when color is not opaque: a transparent or translucent field
// background (Field_Editing_Colors / Editing_Colors.background) shows the
// picture behind it. SDL's default draw blend mode is NONE, which would
// write the color and its alpha straight into the target (black where alpha
// is dropped). The caller's draw blend mode is restored. Opaque colors fill
// exactly as before, without touching the blend mode.
@(private = "package")
fill_rect_with_alpha :: proc(r: ^sdl.Renderer, rect: ^sdl.FRect, color: sdl.Color) {
	set_edit_color(r, color)
	if color.a == 255 {
		fill_rect_snapped(r, rect^)
		return
	}
	if color.a == 0 {
		return // nothing to composite
	}
	previous: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &previous) {
		previous = {}
	}
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	fill_rect_snapped(r, rect^)
	_ = sdl.SetRenderDrawBlendMode(r, previous)
}

// stroke_rect_with_alpha outlines rect with color, skipping the outline when
// alpha is 0 and compositing with BLEND when translucent while restoring the
// caller's draw blend mode. Opaque colors draw without touching the blend mode.
@(private = "package")
stroke_rect_with_alpha :: proc(r: ^sdl.Renderer, rect: ^sdl.FRect, color: sdl.Color) {
	if color.a == 0 {
		return
	}
	set_edit_color(r, color)
	if color.a == 255 {
		stroke_rect_snapped(r, rect^)
		return
	}
	previous: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &previous) {
		previous = {}
	}
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	stroke_rect_snapped(r, rect^)
	_ = sdl.SetRenderDrawBlendMode(r, previous)
}

// Wake at the next phase boundary or idle cutoff, while preserving earlier
// deadlines for the socket, control stream and shutdown signal.
caret_wait_ms :: proc(b: ^Caret_Blink, now: u64, maximum: c.int, focused: bool) -> c.int {
	elapsed := now - b.reset_ms
	if !focused || b.unfocused || b.on_ms == 0 || b.off_ms == 0 || elapsed >= 10_000 { return maximum }
	period := b.on_ms + b.off_ms
	phase := elapsed % period
	end := phase < b.on_ms ? b.on_ms : period
	return c.int(min(u64(maximum), end - phase, 10_000 - elapsed))
}

when ODIN_OS != .Linux && ODIN_OS != .Darwin && ODIN_OS != .Windows {
	platform_caret_period :: proc() -> (u64, u64) { return 530, 530 }
}
