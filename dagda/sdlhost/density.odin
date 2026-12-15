#+private
package sdlhost

import "core:os"

// Snapshots, scripts ending in a headless final frame, and verify have a
// reproducible 1x default even when Cocoa/Metal is selected explicitly.
host_high_density :: proc(headless: bool) -> bool {
	if value, ok := os.lookup_env("DAGDA_SDL_HIGH_PIXEL_DENSITY", context.allocator); ok {
		defer delete(value)
		return value == "1"
	}
	return !headless
}
