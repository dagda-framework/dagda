package dagda

// Native window materials and translucent regions (#439).
//
// Platform-neutral data model kept in dagda core so apps, tools, and
// js_wasm32 consumers can describe window materials and per-region backdrops
// without native dependencies.
//
// Window_Material names the native backdrop treatment an app requests for a
// window or region. Each OS backend maps it to its native equivalent:
//   - Windows 11: DwmSetWindowAttribute(DWMWA_SYSTEMBACKDROP_TYPE)
//       .Mica / .Sidebar / .Window_Background -> DWMSBT_MAINWINDOW (Mica)
//       .Mica_Alt                             -> DWMSBT_TABBEDWINDOW (Mica Alt)
//       .Acrylic / .Popover / .Hud            -> DWMSBT_TRANSIENTWINDOW (Acrylic)
//   - macOS: NSVisualEffectView behind the SDL content view
//       .Mica             -> NSVisualEffectMaterialUnderWindowBackground
//       .Mica_Alt         -> NSVisualEffectMaterialWindowBackground
//       .Acrylic          -> NSVisualEffectMaterialHUDWindow
//       .Sidebar          -> NSVisualEffectMaterialSidebar
//       .Window_Background -> NSVisualEffectMaterialWindowBackground
//       .Popover          -> NSVisualEffectMaterialPopover
//       .Hud              -> NSVisualEffectMaterialHUDWindow
//   - Linux (Wayland / X11): transparent surface buffer for compositor blur
//     plus KDE KWin blur protocol (org_kde_kwin_blur_manager on Wayland,
//     _KDE_NET_WM_BLUR_BEHIND_REGION on X11) when available.
//   - Headless (--snap / --tree), dummy/offscreen drivers, unsupported OS
//     builds, or when System_Appearance.reduce_transparency is true:
//     always falls back to .None (opaque).

Window_Material :: enum u8 {
	None,
	Mica,
	Mica_Alt,
	Acrylic,
	Sidebar,
	Window_Background,
	Popover,
	Hud,
}

// Material_Region describes a sub-region of a window that uses a native
// platform material (for example a macOS vibrancy sidebar or a Wayland/X11
// KDE blur rectangle).
//
// Setting material == .None marks the slot inactive so fixed borrowed arrays
// can clear slots in place between rebuilds.
//
// Geometry:
//   - When bounds.width > 0 && bounds.height > 0, bounds is used directly
//     (in canvas units for a canvas frame, or logical window points for a flow
//     view).
//   - Otherwise, the host looks up id in the current resolved frame and uses
//     that element's bounds.
Material_Region :: struct {
	id:            Object_Id,
	bounds:        Rect,
	material:      Window_Material,
	corner_radius: f32,
	corner_style:  Corner_Style,
}

window_material_name :: proc(m: Window_Material) -> string {
	switch m {
	case .None:              return "none"
	case .Mica:              return "mica"
	case .Mica_Alt:          return "mica_alt"
	case .Acrylic:           return "acrylic"
	case .Sidebar:           return "sidebar"
	case .Window_Background: return "window_background"
	case .Popover:           return "popover"
	case .Hud:               return "hud"
	}
	return "none"
}

window_material_is_translucent :: proc(m: Window_Material) -> bool {
	return m != .None
}

// window_material_effective resolves the active material given the app's
// request, the accessibility reduce_transparency preference, and whether the
// current host backend supports native materials.
window_material_effective :: proc(requested: Window_Material, reduce_transparency: bool, backend_supported: bool) -> Window_Material {
	if requested == .None || reduce_transparency || !backend_supported {
		return .None
	}
	return requested
}

// material_region_active reports whether a Material_Region slot requests a
// live material.
material_region_active :: proc(r: Material_Region) -> bool {
	return r.material != .None
}
