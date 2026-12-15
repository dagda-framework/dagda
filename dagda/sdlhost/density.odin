package sdlhost

import "core:os"

// Snapshots, scripts ending in a headless final frame, and verify have a
// reproducible 1x default even when Cocoa/Metal is selected explicitly.
Window_Density :: enum { Default, Native, One_X }

@(private = "package")
host_high_density :: proc(headless: bool, density: Window_Density) -> bool {
	if value, ok := os.lookup_env("DAGDA_SDL_HIGH_PIXEL_DENSITY", context.allocator); ok {
		defer delete(value)
		return value == "1"
	}
	return density == .Native || (density == .Default && !headless)
}
