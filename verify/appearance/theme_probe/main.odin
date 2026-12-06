// Runner prerequisite probe for #170 acceptance (verification only).
// Opens one real SDL3 window and prints the OS theme SDL reports:
//   THEME initial=<light|dark|unknown> t_ms=<ticks>
//   THEME event=<...> t_ms=<ticks>     on SDL_EVENT_SYSTEM_THEME_CHANGED
//   THEME poll=<...> t_ms=<ticks>      when SDL_GetSystemTheme() changes without an event
// The window is filled white for light and near-black for dark, so a screen
// capture shows what the running process observed. Exits when <stop file>
// exists or after <seconds>.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import sdl "vendor:sdl3"

name :: proc(t: sdl.SystemTheme) -> string {
	#partial switch t {
	case .LIGHT: return "light"
	case .DARK:  return "dark"
	}
	return "unknown"
}

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: theme_probe <stop-file> <seconds>")
		os.exit(2)
	}
	stop := os.args[1]
	secs, _ := strconv.parse_int(os.args[2])
	if !sdl.Init({.VIDEO}) {
		fmt.eprintln("SDL_Init:", sdl.GetError())
		os.exit(2)
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("Dagda theme probe", 480, 240, {})
	if win == nil {
		fmt.eprintln("CreateWindow:", sdl.GetError())
		os.exit(2)
	}
	ren := sdl.CreateRenderer(win, nil)
	fmt.printfln("PROBE driver=%s pid=%d", sdl.GetCurrentVideoDriver(), os.get_pid())
	last := sdl.GetSystemTheme()
	fmt.printfln("THEME initial=%s t_ms=%d", name(last), sdl.GetTicks())
	os.flush(os.stdout)
	deadline := sdl.GetTicks() + u64(secs) * 1000
	for sdl.GetTicks() < deadline && !os.exists(stop) {
		ev: sdl.Event
		for sdl.PollEvent(&ev) {
			#partial switch ev.type {
			case .SYSTEM_THEME_CHANGED:
				last = sdl.GetSystemTheme()
				fmt.printfln("THEME event=%s t_ms=%d", name(last), sdl.GetTicks())
				os.flush(os.stdout)
			case .QUIT:
				return
			}
		}
		if now := sdl.GetSystemTheme(); now != last {
			last = now
			fmt.printfln("THEME poll=%s t_ms=%d", name(now), sdl.GetTicks())
			os.flush(os.stdout)
		}
		v: u8 = last == .DARK ? 24 : 245
		sdl.SetRenderDrawColor(ren, v, v, v, 255)
		sdl.RenderClear(ren)
		sdl.RenderPresent(ren)
		sdl.Delay(50)
	}
	fmt.printfln("PROBE exit t_ms=%d", sdl.GetTicks())
}
