#+build darwin
package sdlhost

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import "dagda:dagda"
import sdl "vendor:sdl3"

// macOS native vibrancy backend (#439).
//
// Attaches and manages NSVisualEffectView subviews positioned behind SDL's
// rendering view inside NSWindow.contentView, supporting both window-wide
// materials and per-region materials (e.g. a vibrant sidebar or popover).
// Synchronizes view frames on window resize, keeps NSAppearance and blending
// mode (behindWindow) aligned with Dagda's effective theme, and tears down
// cleanly when reduce_transparency turns on or the window closes.

@(private = "file")
Mat_Obj :: ^NS.Object

@(private = "file")
mat_send :: intrinsics.objc_send

@(private = "file")
NS_WINDOW_BELOW :: NS.Integer(-1)
@(private = "file")
NS_VISUAL_EFFECT_BLENDING_BEHIND_WINDOW :: NS.Integer(0)
@(private = "file")
NS_VISUAL_EFFECT_STATE_FOLLOWS_WINDOW :: NS.Integer(0)
@(private = "file")
NS_VIEW_WIDTH_HEIGHT_SIZABLE :: NS.UInteger(2 | 16)

// NSVisualEffectMaterial enum values (AppKit).
@(private = "file")
NS_MAT_POPOVER :: NS.Integer(6)
@(private = "file")
NS_MAT_SIDEBAR :: NS.Integer(7)
@(private = "file")
NS_MAT_WINDOW_BACKGROUND :: NS.Integer(12)
@(private = "file")
NS_MAT_HUD_WINDOW :: NS.Integer(13)
@(private = "file")
NS_MAT_UNDER_WINDOW_BACKGROUND :: NS.Integer(21)

@(private = "package")
Material_Platform_State :: struct {
	window_view:     rawptr,          // retained NSVisualEffectView for window-wide material
	region_views:    [dynamic]rawptr, // retained NSVisualEffectViews for material_regions
	made_non_opaque: bool,
}

@(private = "file")
mat_cls :: proc "contextless" (name: cstring) -> Mat_Obj {
	return (Mat_Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
mat_ns_str :: proc "contextless" (s: string) -> Mat_Obj {
	str := mat_send(Mat_Obj, mat_cls("NSString"), "alloc")
	if str == nil {
		return nil
	}
	str = mat_send(Mat_Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4))
	if str == nil {
		return nil
	}
	return mat_send(Mat_Obj, str, "autorelease")
}

@(private = "file")
mat_ns_window :: proc(h: ^Host) -> Mat_Obj {
	if h == nil || h.window == nil || string(sdl.GetCurrentVideoDriver()) != "cocoa" {
		return nil
	}
	return (Mat_Obj)(sdl.GetPointerProperty(sdl.GetWindowProperties(h.window), sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
}

@(private = "file")
mat_ns_material :: proc(m: dagda.Window_Material) -> NS.Integer {
	switch m {
	case .None:              return NS_MAT_WINDOW_BACKGROUND
	case .Mica:              return NS_MAT_UNDER_WINDOW_BACKGROUND
	case .Mica_Alt:          return NS_MAT_WINDOW_BACKGROUND
	case .Acrylic:           return NS_MAT_HUD_WINDOW
	case .Sidebar:           return NS_MAT_SIDEBAR
	case .Window_Background: return NS_MAT_WINDOW_BACKGROUND
	case .Popover:           return NS_MAT_POPOVER
	case .Hud:               return NS_MAT_HUD_WINDOW
	}
	return NS_MAT_WINDOW_BACKGROUND
}

@(private = "file")
mat_create_effect_view :: proc(frame: NS.Rect, mat: dagda.Window_Material, appearance: Mat_Obj, corner_radius: f32, autoresizing: NS.UInteger) -> Mat_Obj {
	cls := mat_cls("NSVisualEffectView")
	if cls == nil {
		return nil
	}
	v := mat_send(Mat_Obj, cls, "alloc")
	if v == nil {
		return nil
	}
	v = mat_send(Mat_Obj, v, "initWithFrame:", frame)
	if v == nil {
		return nil
	}
	mat_configure_effect_view(v, frame, mat, appearance, corner_radius, autoresizing)
	return v
}

@(private = "file")
mat_configure_effect_view :: proc(v: Mat_Obj, frame: NS.Rect, mat: dagda.Window_Material, appearance: Mat_Obj, corner_radius: f32, autoresizing: NS.UInteger) {
	if v == nil {
		return
	}
	mat_send(nil, v, "setFrame:", frame)
	mat_send(nil, v, "setMaterial:", mat_ns_material(mat))
	mat_send(nil, v, "setBlendingMode:", NS_VISUAL_EFFECT_BLENDING_BEHIND_WINDOW)
	mat_send(nil, v, "setState:", NS_VISUAL_EFFECT_STATE_FOLLOWS_WINDOW)
	mat_send(nil, v, "setAutoresizingMask:", autoresizing)
	if appearance != nil {
		mat_send(nil, v, "setAppearance:", appearance)
	}
	if corner_radius > 0 {
		mat_send(nil, v, "setWantsLayer:", NS.BOOL(true))
		if layer := mat_send(Mat_Obj, v, "layer"); layer != nil {
			mat_send(nil, layer, "setCornerRadius:", f64(corner_radius))
			mat_send(nil, layer, "setMasksToBounds:", NS.BOOL(true))
		}
	} else if layer := mat_send(Mat_Obj, v, "layer"); layer != nil {
		mat_send(nil, layer, "setCornerRadius:", f64(0))
	}
}

@(private = "file")
mat_release_view :: proc(v: rawptr) {
	if v == nil {
		return
	}
	obj := (Mat_Obj)(v)
	mat_send(nil, obj, "removeFromSuperview")
	mat_send(nil, obj, "release")
}

@(private = "file")
mat_rect_in_content :: proc(content_bounds: NS.Rect, is_flipped: bool, r: dagda.Rect) -> NS.Rect {
	y := is_flipped ? f64(r.y) : (content_bounds.size.height - f64(r.y) - f64(r.height))
	return {
		origin = {f64(r.x), y},
		size   = {f64(r.width), f64(r.height)},
	}
}

@(private = "package")
material_platform_apply :: proc(
	h: ^Host,
	requested: dagda.Window_Material,
	dark: bool,
	regions: []Material_Resolved_Region,
) -> (active: dagda.Window_Material, regions_active: bool) {
	window := mat_ns_window(h)
	if window == nil {
		return .None, false
	}
	if requested == .None && len(regions) == 0 {
		material_platform_clear(h)
		return .None, false
	}

	NS.scoped_autoreleasepool()

	content_view := mat_send(Mat_Obj, window, "contentView")
	if content_view == nil {
		return .None, false
	}
	content_bounds := mat_send(NS.Rect, content_view, "bounds")
	is_flipped := bool(mat_send(NS.BOOL, content_view, "isFlipped"))

	app_name := dark ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua"
	appearance := mat_send(Mat_Obj, mat_cls("NSAppearance"), "appearanceNamed:", mat_ns_str(app_name))

	// Make the NSWindow non-opaque with a clear background so NSVisualEffectView
	// behind SDL's transparent Metal/OpenGL layer composites cleanly.
	mat_send(nil, window, "setOpaque:", NS.BOOL(false))
	if clear_col := mat_send(Mat_Obj, mat_cls("NSColor"), "clearColor"); clear_col != nil {
		mat_send(nil, window, "setBackgroundColor:", clear_col)
	}
	h.material.platform.made_non_opaque = true

	// 1. Window-wide NSVisualEffectView (when requested != .None).
	if requested != .None {
		if h.material.platform.window_view == nil {
			v := mat_create_effect_view(content_bounds, requested, appearance, 0, NS_VIEW_WIDTH_HEIGHT_SIZABLE)
			if v != nil {
				mat_send(nil, content_view, "addSubview:positioned:relativeTo:", v, NS_WINDOW_BELOW, Mat_Obj(nil))
				h.material.platform.window_view = rawptr(v)
			}
		} else {
			mat_configure_effect_view((Mat_Obj)(h.material.platform.window_view), content_bounds, requested, appearance, 0, NS_VIEW_WIDTH_HEIGHT_SIZABLE)
		}
	} else if h.material.platform.window_view != nil {
		mat_release_view(h.material.platform.window_view)
		h.material.platform.window_view = nil
	}

	// 2. Per-region NSVisualEffectViews (reused across frames, shrunk when regions shrink).
	for len(h.material.platform.region_views) > len(regions) {
		last := pop(&h.material.platform.region_views)
		mat_release_view(last)
	}
	for reg, i in regions {
		frame := mat_rect_in_content(content_bounds, is_flipped, reg.bounds)
		if i < len(h.material.platform.region_views) {
			mat_configure_effect_view((Mat_Obj)(h.material.platform.region_views[i]), frame, reg.material, appearance, reg.corner_radius, 0)
		} else {
			v := mat_create_effect_view(frame, reg.material, appearance, reg.corner_radius, 0)
			if v != nil {
				mat_send(nil, content_view, "addSubview:positioned:relativeTo:", v, NS_WINDOW_BELOW, Mat_Obj(nil))
				append(&h.material.platform.region_views, rawptr(v))
			}
		}
	}

	active = (requested != .None && h.material.platform.window_view != nil) ? requested : .None
	regions_active = len(regions) > 0 && len(h.material.platform.region_views) > 0
	if active == .None && !regions_active {
		material_platform_clear(h)
	}
	return active, regions_active
}

@(private = "package")
material_platform_clear :: proc(h: ^Host) {
	if h == nil {
		return
	}
	NS.scoped_autoreleasepool()
	if h.material.platform.window_view != nil {
		mat_release_view(h.material.platform.window_view)
		h.material.platform.window_view = nil
	}
	for v in h.material.platform.region_views {
		mat_release_view(v)
	}
	clear(&h.material.platform.region_views)

	if h.material.platform.made_non_opaque {
		h.material.platform.made_non_opaque = false
		if window := mat_ns_window(h); window != nil {
			mat_send(nil, window, "setOpaque:", NS.BOOL(true))
			if !h.title_bar_color.last.has_caption {
				if bg := mat_send(Mat_Obj, mat_cls("NSColor"), "windowBackgroundColor"); bg != nil {
					mat_send(nil, window, "setBackgroundColor:", bg)
				}
			}
		}
	}
}

@(private = "package")
material_platform_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	material_platform_clear(h)
	delete(h.material.platform.region_views)
	h.material.platform.region_views = nil
}
