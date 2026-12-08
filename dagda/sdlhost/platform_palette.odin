package sdlhost

import "dagda:dagda"

// Platform defaults for unstyled controls (#171).
//
// An app that sets App.palette or a Button_Style keeps its own colours:
// these values only fill the button and focus-ring fields of the base
// palette (see host_base_palette) that the app left unspecified. The
// .Other row is the historical Dagda look, kept byte-identical so Linux
// and headless captures do not change; the macOS and Windows rows follow
// the stock controls measured by tests/native-reference (see that
// directory's README for the capture evidence and the differences that
// remain accepted).

// Platform_Kind selects which platform's stock-control defaults apply.
// It is a value, not a compile-time branch, so tests can exercise every
// row on any host; host_platform_kind picks the row for this build.
Platform_Kind :: enum {
	Other,
	MacOS,
	Windows,
}

// Platform_Defaults are the unspecified-button and focus-ring colours
// for one platform in one colour scheme.
Platform_Defaults :: struct {
	button_fill:    dagda.Color,
	button_hover:   dagda.Color,
	button_pressed: dagda.Color,
	button_border:  dagda.Color,
	button_text:    dagda.Color,
	focus_ring:     dagda.Color,
}

// host_platform_kind is the platform this binary was built for.
host_platform_kind :: proc() -> Platform_Kind {
	when ODIN_OS == .Darwin {
		return .MacOS
	} else when ODIN_OS == .Windows {
		return .Windows
	} else {
		return .Other
	}
}

// platform_defaults returns the default colours for a platform; light
// selects the light colour scheme, otherwise the dark scheme applies.
platform_defaults :: proc(platform: Platform_Kind, light: bool) -> Platform_Defaults {
	switch platform {
	case .MacOS:
		if light {
			// Stock AppKit push button: white face, dark text, system
			// blue focus ring.
			return {
				button_fill    = {255, 255, 255, 255},
				button_hover   = {242, 242, 247, 255},
				button_pressed = {229, 229, 234, 255},
				button_border  = {199, 199, 204, 255},
				button_text    = {29, 29, 31, 255},
				focus_ring     = {0, 122, 255, 255},
			}
		}
		return {
			button_fill    = {63, 63, 66, 255},
			button_hover   = {74, 74, 79, 255},
			button_pressed = {54, 54, 58, 255},
			button_border  = {99, 99, 102, 255},
			button_text    = {255, 255, 255, 255},
			focus_ring     = {10, 132, 255, 255},
		}
	case .Windows:
		if light {
			// Stock Win32 push button: light grey face, black text.
			// The native focus visual is a dotted rectangle inside the
			// button; the ring here is its closest solid approximation
			// (accepted difference, see tests/native-reference).
			return {
				button_fill    = {240, 240, 240, 255},
				button_hover   = {229, 241, 251, 255},
				button_pressed = {204, 228, 247, 255},
				button_border  = {173, 173, 173, 255},
				button_text    = {0, 0, 0, 255},
				focus_ring     = {0, 0, 0, 255},
			}
		}
		return {
			button_fill    = {45, 45, 45, 255},
			button_hover   = {56, 56, 56, 255},
			button_pressed = {38, 38, 38, 255},
			button_border  = {90, 90, 90, 255},
			button_text    = {255, 255, 255, 255},
			focus_ring     = {255, 255, 255, 255},
		}
	case .Other:
		// The historical Dagda defaults (LEGACY_PALETTE's button and
		// focus colours); changing these would repaint every existing
		// capture, so this row is a compatibility contract, not a
		// platform claim.
		return {
			button_fill    = {52, 108, 194, 255},
			button_hover   = {64, 124, 214, 255},
			button_pressed = {46, 98, 178, 255},
			button_border  = {118, 176, 255, 255},
			button_text    = {248, 250, 255, 255},
			focus_ring     = {255, 206, 84, 255},
		}
	}
	return {}
}
