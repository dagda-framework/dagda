package sdlhost

import "core:c"
import sdl "vendor:sdl3"

// Set individual colors to override the field palette. Omitted accents are
// derived from the committed text and the focused field background.
Editing_Colors :: struct {
	text, background, caret, selection, preedit_background, focus_border: Maybe(sdl.Color),
}

Editing_Palette :: struct {
	text, background, caret, selection, preedit_background, focus_border: sdl.Color,
}

editing_palette :: proc(colors: Editing_Colors, text, background: sdl.Color) -> Editing_Palette {
	fg := colors.text.(sdl.Color) or_else text
	bg := colors.background.(sdl.Color) or_else background
	mix :: proc(a, b: sdl.Color, percent: u32) -> sdl.Color {
		channel :: proc(x, y: u8, p: u32) -> u8 {
			return u8((u32(x)*(100-p) + u32(y)*p + 50)/100)
		}
		return {channel(a.r, b.r, percent), channel(a.g, b.g, percent), channel(a.b, b.b, percent), 255}
	}
	return {
		text = fg, background = bg,
		caret             = colors.caret.(sdl.Color) or_else fg,
		selection         = colors.selection.(sdl.Color) or_else mix(bg, fg, 40),
		preedit_background = colors.preedit_background.(sdl.Color) or_else mix(bg, fg, 20),
		focus_border      = colors.focus_border.(sdl.Color) or_else mix(bg, fg, 65),
	}
}

Caret_Blink :: struct {
	on_ms, off_ms, reset_ms: u64,
	unfocused, hidden: bool,
}

caret_blink_init :: proc(window: ^sdl.Window) -> Caret_Blink {
	b := Caret_Blink{reset_ms = sdl.GetTicks(), unfocused = .INPUT_FOCUS not_in sdl.GetWindowFlags(window)}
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
