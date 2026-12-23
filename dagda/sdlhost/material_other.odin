#+build !windows
#+build !darwin
#+build !linux
package sdlhost

import "dagda:dagda"

// Neutral fallback for platforms without native window materials.
// Always reports .None so the window renders with readable opaque colours.

@(private = "package")
Material_Platform_State :: struct {}

@(private = "package")
material_platform_apply :: proc(
	h: ^Host,
	requested: dagda.Window_Material,
	dark: bool,
	regions: []Material_Resolved_Region,
) -> (active: dagda.Window_Material, regions_active: bool) {
	_ = h
	_ = requested
	_ = dark
	_ = regions
	return .None, false
}

@(private = "package")
material_platform_clear :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
material_platform_destroy :: proc(h: ^Host) {
	_ = h
}
