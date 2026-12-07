#+build !linux
package sdlhost

import "core:c"

// platform_find_family looks up an installed family by name. Outside Linux
// only App.font_families are searched for now (#219): an installed family
// that is not registered falls back to the UI font.
@(private = "package")
platform_find_family :: proc(name: string) -> (paths: [4]string, indices: [4]c.long, ok: bool) {
	return {}, {}, false
}
