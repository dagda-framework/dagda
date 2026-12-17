package sdlhost

import "core:c"
import "core:os"
import sdl "vendor:sdl3"

// Explicit orders describe the window's initial output. Auto consults the
// platform for each output. The zero value preserves smooth grayscale.
Text_AA :: enum u8 { Grayscale, Auto, RGB, BGR }

@(private = "package")
LCD_Order :: enum u8 { Gray, RGB, BGR }

@(private = "package")
FT_RENDER_MODE_LCD :: c.int(3)

@(private = "package")
lcd_window_init :: proc(h: ^Host, deterministic: bool) {
	if deterministic || h.font.legacy_text { return }
	h.lcd_request = h.app.text_aa
	buf: [32]u8
	if raw, err := os.lookup_env_buf(buf[:], "DAGDA_TEXT_AA"); err == nil {
		switch raw {
		case "auto": h.lcd_request = .Auto
		case "rgb": h.lcd_request = .RGB
		case "bgr": h.lcd_request = .BGR
		case: h.lcd_request = .Grayscale
		}
	}
	if h.lcd_request == .Grayscale { return }
	h.lcd_display = sdl.GetDisplayForWindow(h.window)
	lcd_window_refresh(h)
}

@(private = "package")
lcd_window_refresh :: proc(h: ^Host) {
	if h.lcd_request == .Grayscale { return }
	display := sdl.GetDisplayForWindow(h.window)
	order: LCD_Order
	density := sdl.GetWindowPixelDensity(h.window)
	display_scale := sdl.GetWindowDisplayScale(h.window)
	if display != 0 && density > 0 && density < 1.75 && display_scale > 0 && display_scale < 1.75 {
		order = lcd_output_order(h, display)
	}
	if order != h.font.lcd_order {
		h.font.lcd_order = order
		damage_invalidate_all(&h.damage)
		h.needs_redraw = true
	}
}

@(private = "package")
lcd_text_enabled :: #force_inline proc(font: ^Font, sx, sy: f32) -> bool {
	return font.lcd_order != .Gray && !font.atlas.lcd_unavailable && !font.legacy_text && sx == sy && sx > 0 && sx < 1.75
}

// Coverage has already passed through the foreground's tone LUT. Physical
// subpixels have no single source alpha; only blend LCD on opaque pixels.
// A translucent intermediate uses mean coverage for all four components.
@(private = "package")
lcd_blend_row :: proc(row, mask: []u8, tint: sdl.Color, order: LCD_Order) {
	red := order == .RGB ? 0 : 2
	for i in 0..<len(row)/4 {
		out := row[4*i:][:4]
		cov := mask[3*i:][:3]
		if cov[0] | cov[1] | cov[2] == 0 { continue }
		if out[3] != 255 {
			gray := (u32(cov[0]) + u32(cov[1]) + u32(cov[2]) + 1) / 3
			atlas_tint((^[4]u8)(raw_data(out)), tint, u8(gray))
			continue
		}
		blend :: #force_inline proc(dst, src, coverage, opacity: u8) -> u8 {
			a := (u32(coverage)*u32(opacity) + 127)/255
			return u8((u32(src)*a + u32(dst)*(255-a) + 127)/255)
		}
		out[0] = blend(out[0], tint.r, cov[red], tint.a)
		out[1] = blend(out[1], tint.g, cov[1], tint.a)
		out[2] = blend(out[2], tint.b, cov[2-red], tint.a)
	}
}

@(private = "file")
lcd_output_order :: proc(h: ^Host, display: sdl.DisplayID) -> LCD_Order {
	if h.lcd_request != .Auto && display != h.lcd_display { return .Gray }
	when ODIN_OS == .Windows {
		return lcd_windows_order(display, h.lcd_request)
	} else {
		if h.lcd_request == .Auto {
			when ODIN_OS == .Linux {
				switch string(sdl.GetCurrentVideoDriver()) {
				case "x11": return lcd_x11_order(h.window, display)
				case "wayland": return lcd_wayland_order(h.window, display)
				}
			}
			return .Gray
		}
		when ODIN_OS == .Darwin {
			if !lcd_cocoa_unrotated(h.window) { return .Gray }
		} else {
			natural := sdl.GetNaturalDisplayOrientation(display)
			if natural == .UNKNOWN || sdl.GetCurrentDisplayOrientation(display) != natural { return .Gray }
		}
		return h.lcd_request == .RGB ? .RGB : .BGR
	}
}
