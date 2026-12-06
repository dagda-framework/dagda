#+build windows
package sdlhost

import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import "dagda:dagda"

// Windows platform system appearance and Segoe UI system font defaults.
//
// Queries SDL3 GetSystemTheme(), Win32 SystemParametersInfoW (client-area
// animation -> reduced motion, high contrast), and HKCU registry keys
// (AppsUseLightTheme, DWM AccentColor, Accessibility TextScaleFactor).

@(private = "file")
SPI_GETHIGHCONTRAST         :: u32(0x0042)
@(private = "file")
SPI_GETCLIENTAREAANIMATION  :: u32(0x1042)
@(private = "file")
HCF_HIGHCONTRASTON          :: u32(0x00000001)
@(private = "file")
RRF_RT_REG_DWORD            :: u32(0x00000010)

@(private = "file")
WIN_HIGHCONTRASTW :: struct {
	cbSize:            u32,
	dwFlags:           u32,
	lpszDefaultScheme: [^]u16,
}

foreign import advapi32_app "system:advapi32.lib"
foreign advapi32_app {
	RegGetValueW :: proc "system" (
		hkey: win32.HKEY,
		lpSubKey: win32.LPCWSTR,
		lpValue: win32.LPCWSTR,
		dwFlags: u32,
		pdwType: ^u32,
		pvData: rawptr,
		pcbData: ^u32,
	) -> i32 ---
}

@(private = "file")
win_reg_read_u32 :: proc(subkey: string, value: string) -> (res: u32, ok: bool) {
	sk := win32.utf8_to_wstring(subkey, context.temp_allocator)
	vn := win32.utf8_to_wstring(value, context.temp_allocator)
	data: u32
	size: u32 = size_of(u32)
	rc := RegGetValueW(win32.HKEY_CURRENT_USER, sk, vn, RRF_RT_REG_DWORD, nil, &data, &size)
	if rc != 0 {
		return 0, false
	}
	return data, true
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme = appearance_sdl_color_scheme(),
		text_scale   = 1.0,
		contrast     = .Normal,
	}

	if out.color_scheme == .Unspecified {
		if light, ok := win_reg_read_u32("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "AppsUseLightTheme"); ok {
			out.color_scheme = light != 0 ? .Light : .Dark
		}
	}

	// DWM AccentColor is stored as 0xAABBGGRR.
	if abgr, ok := win_reg_read_u32("Software\\Microsoft\\Windows\\DWM", "AccentColor"); ok {
		out.accent = {
			r = u8(abgr & 0xff),
			g = u8((abgr >> 8) & 0xff),
			b = u8((abgr >> 16) & 0xff),
			a = 255,
		}
		out.has_accent = true
	}

	// Accessibility TextScaleFactor is an integer percentage (100..225).
	if pct, ok := win_reg_read_u32("Software\\Microsoft\\Accessibility", "TextScaleFactor"); ok && pct >= 50 && pct <= 400 {
		out.text_scale = f32(pct) / 100.0
	}

	// Reduced motion: SPI_GETCLIENTAREAANIMATION == FALSE.
	anim: win32.BOOL = true
	if win32.SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &anim, 0) {
		if !anim {
			out.reduced_motion = true
		}
	}

	// High contrast: SPI_GETHIGHCONTRAST.
	hc := WIN_HIGHCONTRASTW{cbSize = size_of(WIN_HIGHCONTRASTW)}
	if win32.SystemParametersInfoW(SPI_GETHIGHCONTRAST, size_of(WIN_HIGHCONTRASTW), &hc, 0) {
		if (hc.dwFlags & HCF_HIGHCONTRASTON) != 0 {
			out.contrast = .High
		}
	}

	return dagda.appearance_normalize(out)
}

@(private = "package")
platform_system_fonts :: proc() -> (list: Platform_Font_List, ok: bool) {
	primaries := [?]string{
		"C:/Windows/Fonts/segoeui.ttf",
		"C:/Windows/Fonts/arial.ttf",
	}
	for p in primaries {
		if os.exists(p) {
			if cloned, cerr := strings.clone(p); cerr == nil && len(cloned) == len(p) {
				list.primary = cloned
				break
			}
		}
	}
	if len(list.primary) == 0 {
		return {}, false
	}
	fallbacks := [?]string{
		"C:/Windows/Fonts/seguisym.ttf",
		"C:/Windows/Fonts/malgun.ttf",
		"C:/Windows/Fonts/YuGothM.ttc",
		"C:/Windows/Fonts/meiryo.ttc",
		"C:/Windows/Fonts/msgothic.ttc",
		"C:/Windows/Fonts/msyh.ttc",
	}
	for fb in fallbacks {
		if fb != list.primary && os.exists(fb) {
			if cloned, cerr := strings.clone(fb); cerr == nil && len(cloned) == len(fb) {
				append(&list.fallbacks, cloned)
			}
		}
	}
	return list, true
}
