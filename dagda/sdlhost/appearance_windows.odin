#+build windows
package sdlhost

import "core:c"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import "dagda:dagda"

// Windows platform system appearance and OS-selected UI font resolution.
//
// Appearance:
//   - Light/Dark: SDL3 GetSystemTheme() + HKCU Personalize\AppsUseLightTheme
//   - Accent: HKCU DWM\AccentColor
//   - Text scale: HKCU Accessibility\TextScaleFactor
//   - Reduced motion: SPI_GETCLIENTAREAANIMATION
//   - High contrast: SPI_GETHIGHCONTRAST
//
// Fonts:
//   - Primary UI face: SPI_GETNONCLIENTMETRICS -> lfMessageFont.lfFaceName,
//     resolved via HKLM/HKCU ...\Windows NT\CurrentVersion\Fonts against the
//     live Windows Fonts directory from GetWindowsDirectoryW (no hardcoded C:).
//   - Fallback chain: HKLM ...\Windows NT\CurrentVersion\FontLink\SystemLink
//     (REG_MULTI_SZ entries "FILENAME.TTC,FaceName") with TTC face-hint matching.
//   - Fixed filenames under <WinDir>\Fonts are used only as a last resort.

@(private = "file")
SPI_GETNONCLIENTMETRICS    :: u32(0x0029)
@(private = "file")
SPI_GETHIGHCONTRAST        :: u32(0x0042)
@(private = "file")
SPI_GETKEYBOARDCUES        :: u32(0x100A)
@(private = "file")
SPI_GETCLIENTAREAANIMATION :: u32(0x1042)
@(private = "file")
HCF_HIGHCONTRASTON         :: u32(0x00000001)
@(private = "file")
RRF_RT_REG_SZ              :: u32(0x00000002)
@(private = "file")
RRF_RT_REG_DWORD           :: u32(0x00000010)
@(private = "file")
RRF_RT_REG_MULTI_SZ        :: u32(0x00000020)

@(private = "file")
WIN_HIGHCONTRASTW :: struct {
	cbSize:            u32,
	dwFlags:           u32,
	lpszDefaultScheme: [^]u16,
}

@(private = "file")
WIN_LOGFONTW :: struct {
	lfHeight:         i32,
	lfWidth:          i32,
	lfEscapement:     i32,
	lfOrientation:    i32,
	lfWeight:         i32,
	lfItalic:         u8,
	lfUnderline:      u8,
	lfStrikeOut:      u8,
	lfCharSet:        u8,
	lfOutPrecision:   u8,
	lfClipPrecision:  u8,
	lfQuality:        u8,
	lfPitchAndFamily: u8,
	lfFaceName:       [32]u16,
}
#assert(size_of(WIN_LOGFONTW) == 92)

@(private = "file")
WIN_NONCLIENTMETRICSW :: struct {
	cbSize:             u32,
	iBorderWidth:       i32,
	iScrollWidth:       i32,
	iScrollHeight:      i32,
	iCaptionWidth:      i32,
	iCaptionHeight:     i32,
	lfCaptionFont:      WIN_LOGFONTW,
	iSmCaptionWidth:    i32,
	iSmCaptionHeight:   i32,
	lfSmCaptionFont:    WIN_LOGFONTW,
	iMenuWidth:         i32,
	iMenuHeight:        i32,
	lfMenuFont:         WIN_LOGFONTW,
	lfStatusFont:       WIN_LOGFONTW,
	lfMessageFont:      WIN_LOGFONTW,
	iPaddedBorderWidth: i32,
}
#assert(size_of(WIN_NONCLIENTMETRICSW) == 504)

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

foreign import kernel32_app "system:kernel32.lib"
foreign kernel32_app {
	GetWindowsDirectoryW :: proc "system" (lpBuffer: [^]u16, uSize: u32) -> u32 ---
}

@(private = "package")
win_reg_read_u32 :: proc(root: win32.HKEY, subkey: string, value: string) -> (res: u32, ok: bool) {
	sk := win32.utf8_to_wstring(subkey, context.temp_allocator)
	vn := win32.utf8_to_wstring(value, context.temp_allocator)
	data: u32
	size: u32 = size_of(u32)
	rc := RegGetValueW(root, sk, vn, RRF_RT_REG_DWORD, nil, &data, &size)
	if rc != 0 {
		return 0, false
	}
	return data, true
}

@(private = "file")
win_reg_read_string :: proc(root: win32.HKEY, subkey: string, value: string, allocator := context.temp_allocator) -> (string, bool) {
	sk := win32.utf8_to_wstring(subkey, context.temp_allocator)
	vn := win32.utf8_to_wstring(value, context.temp_allocator)
	size: u32 = 0
	if RegGetValueW(root, sk, vn, RRF_RT_REG_SZ, nil, nil, &size) != 0 || size < 2 {
		return "", false
	}
	wbuf := make([]u16, (size + 1) / 2, context.temp_allocator)
	if RegGetValueW(root, sk, vn, RRF_RT_REG_SZ, nil, raw_data(wbuf), &size) != 0 {
		return "", false
	}
	s, err := win32.wstring_to_utf8(cstring16(raw_data(wbuf)), int(size / 2), allocator)
	if err != nil || len(s) == 0 {
		return "", false
	}
	return s, true
}

@(private = "package")
win_fonts_dir :: proc(allocator := context.temp_allocator) -> string {
	wbuf: [512]u16
	n := GetWindowsDirectoryW(raw_data(wbuf[:]), u32(len(wbuf)))
	if n > 0 && n < u32(len(wbuf)) {
		if base, err := win32.utf16_to_utf8(wbuf[:n], context.temp_allocator); err == nil && len(base) > 0 {
			joined, jerr := strings.concatenate({base, "\\Fonts"}, allocator)
			if jerr == nil && len(joined) > 0 {
				return joined
			}
		}
	}
	return "C:\\Windows\\Fonts"
}

@(private = "package")
win_resolve_font_path :: proc(fonts_dir: string, entry: string, allocator := context.temp_allocator) -> string {
	e := strings.trim_space(entry)
	if len(e) == 0 { return "" }
	// Absolute drive path (e.g. "D:\Users\...\font.ttf") or UNC path.
	if (len(e) >= 2 && e[1] == ':') || strings.has_prefix(e, "\\\\") || strings.has_prefix(e, "/") {
		if cloned, err := strings.clone(e, allocator); err == nil {
			return cloned
		}
		return ""
	}
	joined, err := strings.concatenate({fonts_dir, "\\", e}, allocator)
	if err != nil { return "" }
	return joined
}

@(private = "file")
win_lookup_font_file_for_family :: proc(fonts_dir: string, family: string, allocator := context.temp_allocator) -> (string, bool) {
	if len(family) == 0 { return "", false }
	FONTS_KEY :: "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts"
	suffixes := [?]string{
		" (TrueType)",
		" Regular (TrueType)",
		" (OpenType)",
		" Regular (OpenType)",
		"",
	}
	roots := [?]win32.HKEY{win32.HKEY_LOCAL_MACHINE, win32.HKEY_CURRENT_USER}
	for root in roots {
		for suf in suffixes {
			val_name, cerr := strings.concatenate({family, suf}, context.temp_allocator)
			if cerr != nil { continue }
			if raw_file, ok := win_reg_read_string(root, FONTS_KEY, val_name, context.temp_allocator); ok {
				full := win_resolve_font_path(fonts_dir, raw_file, allocator)
				if len(full) > 0 && os.exists(full) {
					return full, true
				}
			}
		}
	}
	return "", false
}

@(private = "file")
win_add_system_link_fallbacks :: proc(list: ^Platform_Font_List, fonts_dir: string, family: string) {
	if len(family) == 0 { return }
	LINK_KEY :: "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink"
	sk := win32.utf8_to_wstring(LINK_KEY, context.temp_allocator)
	vn := win32.utf8_to_wstring(family, context.temp_allocator)
	size: u32 = 0
	if RegGetValueW(win32.HKEY_LOCAL_MACHINE, sk, vn, RRF_RT_REG_MULTI_SZ, nil, nil, &size) != 0 || size < 4 {
		return
	}
	wbuf := make([]u16, (size + 1) / 2, context.temp_allocator)
	if RegGetValueW(win32.HKEY_LOCAL_MACHINE, sk, vn, RRF_RT_REG_MULTI_SZ, nil, raw_data(wbuf), &size) != 0 {
		return
	}
	MAX_FALLBACKS :: 20
	total := int(size / 2)
	pos := 0
	for pos < total && len(list.fallbacks) < MAX_FALLBACKS {
		start := pos
		for pos < total && wbuf[pos] != 0 { pos += 1 }
		if pos == start { break } // double NUL ends REG_MULTI_SZ
		if line, err := win32.utf16_to_utf8(wbuf[start:pos], context.temp_allocator); err == nil && len(line) > 0 {
			// Format: "FILENAME.TTC,FaceName[,scale1,scale2]" or "FILENAME.TTF"
			file_part := line
			face_hint := ""
			if comma := strings.index_byte(line, ','); comma >= 0 {
				file_part = strings.trim_space(line[:comma])
				rest := strings.trim_space(line[comma + 1:])
				if c2 := strings.index_byte(rest, ','); c2 >= 0 {
					face_hint = strings.trim_space(rest[:c2])
				} else {
					face_hint = rest
				}
			}
			full := win_resolve_font_path(fonts_dir, file_part, context.temp_allocator)
			if len(full) > 0 && os.exists(full) {
				face_idx := len(face_hint) > 0 ? c.long(-1) : c.long(0)
				_ = platform_font_list_add_fallback(list, full, face_idx, face_hint)
			}
		}
		pos += 1
	}
}

@(private = "package")
platform_always_show_access_keys :: proc() -> bool {
	cues: win32.BOOL = false
	if win32.SystemParametersInfoW(SPI_GETKEYBOARDCUES, 0, &cues, 0) {
		return bool(cues)
	}
	return false
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme = appearance_sdl_color_scheme(),
		text_scale   = 1.0,
		contrast     = .Normal,
	}

	if out.color_scheme == .Unspecified {
		if light, ok := win_reg_read_u32(win32.HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "AppsUseLightTheme"); ok {
			out.color_scheme = light != 0 ? .Light : .Dark
		}
	}

	// DWM AccentColor is stored as 0xAABBGGRR.
	if abgr, ok := win_reg_read_u32(win32.HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\DWM", "AccentColor"); ok {
		out.accent = {
			r = u8(abgr & 0xff),
			g = u8((abgr >> 8) & 0xff),
			b = u8((abgr >> 16) & 0xff),
			a = 255,
		}
		out.has_accent = true
	}

	// Accessibility TextScaleFactor is an integer percentage (100..225).
	if pct, ok := win_reg_read_u32(win32.HKEY_CURRENT_USER, "Software\\Microsoft\\Accessibility", "TextScaleFactor"); ok && pct >= 50 && pct <= 400 {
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

	// Windows "Always show scrollbars" (#440): DynamicScrollbars == 0 means
	// always show; 1 (or absent on modern Windows) means overlay scrollbars.
	out.scrollbar_style = .Overlay
	if dyn_sb, ok := win_reg_read_u32(win32.HKEY_CURRENT_USER, "Control Panel\\Accessibility", "DynamicScrollbars"); ok {
		if dyn_sb == 0 {
			out.scrollbar_style = .Always
		}
	}

	// Windows 11 transparency effects preference (#439): EnableTransparency == 0
	// maps to reduce_transparency = true.
	if et, ok := win_reg_read_u32(win32.HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "EnableTransparency"); ok {
		if et == 0 {
			out.reduce_transparency = true
		}
	}

	return dagda.appearance_normalize(out)
}

@(private = "package")
platform_system_fonts :: proc(follow_desktop := false, include_fallbacks := true) -> (list: Platform_Font_List, ok: bool) {
	_ = follow_desktop // the platform UI font is the desktop font here
	fonts_dir := win_fonts_dir(context.temp_allocator)
	ui_family := ""

	// 1. Query OS-configured message/UI font from SPI_GETNONCLIENTMETRICS.
	ncm := WIN_NONCLIENTMETRICSW{cbSize = size_of(WIN_NONCLIENTMETRICSW)}
	if win32.SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, size_of(WIN_NONCLIENTMETRICSW), &ncm, 0) {
		n := 0
		for n < len(ncm.lfMessageFont.lfFaceName) && ncm.lfMessageFont.lfFaceName[n] != 0 {
			n += 1
		}
		if n > 0 {
			if fam, err := win32.utf16_to_utf8(ncm.lfMessageFont.lfFaceName[:n], context.temp_allocator); err == nil {
				ui_family = strings.trim_space(fam)
			}
		}
	}

	if len(ui_family) > 0 {
		if primary_path, found := win_lookup_font_file_for_family(fonts_dir, ui_family, context.temp_allocator); found {
			_ = platform_font_list_set_primary(&list, primary_path, -1, ui_family)
		}
		// 2. Query Windows FontLink\SystemLink fallback chain for the OS UI family.
		if include_fallbacks {
			win_add_system_link_fallbacks(&list, fonts_dir, ui_family)
		}
	}

	// 3. Last-resort fallback under live <WinDir>\Fonts if registry lookup failed.
	if len(list.primary.path) == 0 {
		for fname in ([?]string{"segoeui.ttf", "arial.ttf"}) {
			p := win_resolve_font_path(fonts_dir, fname, context.temp_allocator)
			if len(p) > 0 && os.exists(p) {
				if platform_font_list_set_primary(&list, p, 0) {
					break
				}
			}
		}
	}
	if len(list.primary.path) == 0 {
		platform_font_list_destroy(&list)
		return {}, false
	}
	if include_fallbacks && len(list.fallbacks) == 0 {
		for fname in ([?]string{"seguisym.ttf", "malgun.ttf", "YuGothM.ttc", "meiryo.ttc", "msgothic.ttc", "msyh.ttc"}) {
			p := win_resolve_font_path(fonts_dir, fname, context.temp_allocator)
			if len(p) > 0 && os.exists(p) {
				_ = platform_font_list_add_fallback(&list, p, 0)
			}
		}
	}
	return list, true
}
