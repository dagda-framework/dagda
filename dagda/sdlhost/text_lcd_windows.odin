#+private
package sdlhost

import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import sdl "vendor:sdl3"

// Read the per-device ClearType pixel structure. The system-wide orientation
// preference can describe a different monitor in a mixed-display setup.
lcd_windows_order :: proc(display: sdl.DisplayID, request: Text_AA) -> LCD_Order {
	monitor := win.HMONITOR(sdl.GetPointerProperty(sdl.GetDisplayProperties(display), sdl.PROP_DISPLAY_WINDOWS_HMONITOR_POINTER, nil))
	info: win.MONITORINFOEXW
	info.cbSize = size_of(info)
	if monitor == nil || !win.GetMonitorInfoW(monitor, (^win.MONITORINFO)(&info)) { return .Gray }

	mode: win.DEVMODEW
	mode.dmSize = size_of(mode)
	if !win.EnumDisplaySettingsW(win.LPCWSTR(&info.szDevice[0]), win.ENUM_CURRENT_SETTINGS, &mode) ||
	   mode.dmFields & 0x80 == 0 || mode.dmDisplayOrientation != 0 { return .Gray } // DM_DISPLAYORIENTATION
	if request == .RGB { return .RGB }
	if request == .BGR { return .BGR }

	n := 0
	for n < len(info.szDevice) && info.szDevice[n] != 0 { n += 1 }
	name, err := win.utf16_to_utf8(info.szDevice[:n], context.temp_allocator)
	if err != nil { return .Gray }
	device := strings.trim_prefix(name, `\\.\`)
	key := fmt.tprintf(`SOFTWARE\Microsoft\Avalon.Graphics\%s`, device)
	structure, ok := win_reg_read_u32(win.HKEY_LOCAL_MACHINE, key, "PixelStructure")
	if ok {
		switch structure {
		case 1: return .RGB
		case 2: return .BGR
		}
	}
	return .Gray
}
