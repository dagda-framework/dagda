package sdlhost

import "core:os"
import "core:fmt"
import "core:strings"

// Snapshots, scripts ending in a headless final frame, and verify have a
// reproducible 1x default even when Cocoa/Metal is selected explicitly.
Window_Density :: enum { Default, Native, One_X }

@(private = "package")
host_high_density :: proc(headless: bool, density: Window_Density) -> bool {
	if value, ok := os.lookup_env("DAGDA_SDL_HIGH_PIXEL_DENSITY", context.allocator); ok {
		defer delete(value)
		for token in ([?]string{"1","true","yes","on"}) {
			if strings.equal_fold(value, token) { return true }
		}
		for token in ([?]string{"0","false","no","off"}) {
			if strings.equal_fold(value, token) { return false }
		}
		fmt.eprintf("warning: ignoring unrecognized DAGDA_SDL_HIGH_PIXEL_DENSITY=%q\n", value)
	}
	return density == .Native || (density == .Default && !headless)
}
