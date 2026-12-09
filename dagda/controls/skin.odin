package controls

import "core:mem"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Skins (#314): named token sets an app registers next to the built-in
// Light and Dark sets and switches between at runtime. A skin is only
// Tokens: colours, metrics and, in Tokens.surfaces, a dagda.Surface
// (#312) for each surface role. Every library control reads its role's
// surface, so choosing a skin restyles every control in the next frame.
// See docs/skins.md.

// Token_Surfaces gives each surface role an optional face: a colour,
// gradient, image, bevel and shadow (#312). nil keeps the flat colour
// token of the same name exactly, so tokens() (which sets none of them)
// paints as it always has.
//
// Lengths inside a surface (bevel width, shadow offset, blur and spread)
// are canvas units before Tokens.scale, like the metric tokens: a control
// multiplies them by the scale when it paints. Gradient coordinates are
// the shape's own 0..1 space. An image keeps its natural size (pixels /
// Image_Source.scale) at every Tokens.scale. Gradient stops are borrowed:
// keep them alive while the skin is registered.
Token_Surfaces :: struct {
	sheet:            Maybe(dagda.Surface), // under every control, the whole canvas
	surface:          Maybe(dagda.Surface), // panels, toolbars, lists, tab panels, unchecked boxes
	surface_raised:   Maybe(dagda.Surface), // dialogs, slider knobs
	surface_sunken:   Maybe(dagda.Surface), // text fields, slider tracks, switch tracks
	control:          Maybe(dagda.Surface), // a standard button face
	control_hover:    Maybe(dagda.Surface),
	control_pressed:  Maybe(dagda.Surface),
	control_disabled: Maybe(dagda.Surface),
}

// Skin is one named look. light and dark are the token sets for each
// system scheme, as tokens() returns them at scale 1 (the skin's own
// metrics, before scale). Give both and the skin follows the scheme
// passed to set_theme (and so the system, with follow_system); give one
// and that variant is used whatever the scheme. A skin with neither is
// refused.
Skin :: struct {
	name:  string,
	light: Maybe(Tokens),
	dark:  Maybe(Tokens),
}

// DEFAULT_SKIN names the built-in Light and Dark token sets. It is always
// registered and selected until the app uses another.
DEFAULT_SKIN :: "default"

// SKIN_ENV pins the skin by name for a run, the way DAGDA_APPEARANCE_SCHEME
// pins the scheme: `dagda verify` sets it to run every registered skin.
// While it names a registered skin, use_skin still records the app's
// choice but the pinned skin paints.
SKIN_ENV :: "DAGDA_SKIN"

// Skin_Error says why set_skins refused a table.
Skin_Error :: enum u8 {
	None,
	Empty_Name,    // a name is ""
	Reserved_Name, // a name is DEFAULT_SKIN
	Duplicate,     // two skins share a name
	No_Variant,    // a skin sets neither light nor dark
	Out_Of_Memory, // the name list for dagda verify could not be allocated
}

// Skin_State is the Ui's borrowed skin table and the theme inputs last
// given to set_theme, so use_skin can restyle without the app repeating
// them.
@(private = "package")
Skin_State :: struct {
	skins:    []Skin, // borrowed from the app (set_skins)
	selected: int,    // 0 is DEFAULT_SKIN, i + 1 is skins[i]
	pinned:   int,    // the SKIN_ENV skin once registered, else -1
	env:      [64]u8,
	env_len:  int,

	scheme:        Scheme,
	scale:         f32,
	high_contrast: bool,

	// What dagda verify reads through App.skin_report (#165). names is
	// owned by the Ui: DEFAULT_SKIN, then each skin's name.
	names:  []string,
	pairs:  [SKIN_CONTRAST_PAIRS]sdlhost.Skin_Contrast,
	report: sdlhost.Skin_Report,
}

@(private = "package")
SKIN_CONTRAST_PAIRS :: 11

@(private = "package")
skin_state_init :: proc(s: ^Skin_State) {
	s.pinned = -1
	s.scale = 1
	if v, found := os.lookup_env(SKIN_ENV, context.temp_allocator); found && len(v) > 0 && len(v) <= len(s.env) {
		s.env_len = copy(s.env[:], v)
		if v == DEFAULT_SKIN {
			s.pinned = 0
		}
	}
}

@(private = "package")
skin_state_destroy :: proc(s: ^Skin_State, allocator: mem.Allocator) {
	delete(s.names, allocator)
	s.names = nil
}

// set_skins gives the Ui the app's skins, which the app can then select
// with use_skin. The table is borrowed, like every App table: keep it (and
// the names and gradient stops it points to) in the app's own struct,
// unchanged while the Ui uses it, and call set_skins again after changing
// it. Call it on the host thread, normally once after ui_init. A table
// with an empty, reserved ("default") or repeated name, or a skin with no
// variant, is refused whole: err says why and at is the first bad skin's
// index; the Ui keeps its previous table. The selected skin stays selected
// when the new table still has its name, else the default is selected.
set_skins :: proc(ui: ^Ui, skins: []Skin) -> (err: Skin_Error, at: int) {
	s := &ui.skin
	for sk, i in skins {
		_, has_light := sk.light.?
		_, has_dark := sk.dark.?
		switch {
		case len(sk.name) == 0:
			return .Empty_Name, i
		case sk.name == DEFAULT_SKIN:
			return .Reserved_Name, i
		case !has_light && !has_dark:
			return .No_Variant, i
		}
		for other in skins[:i] {
			if other.name == sk.name {
				return .Duplicate, i
			}
		}
	}
	names, alloc_err := make([]string, len(skins) + 1, ui.allocator)
	if alloc_err != nil {
		return .Out_Of_Memory, 0
	}
	names[0] = DEFAULT_SKIN
	for sk, i in skins {
		names[i + 1] = sk.name
	}
	keep := skin_name(ui, s.selected)
	skin_state_destroy(s, ui.allocator)
	s.names = names
	s.skins = skins
	s.selected = max(skin_index(ui, keep), 0)
	s.pinned = -1
	if s.env_len > 0 {
		s.pinned = skin_index(ui, string(s.env[:s.env_len]))
	}
	if len(skins) == 0 {
		s.report = {}
	}
	apply_theme(ui)
	return .None, 0
}

// use_skin selects a registered skin, or DEFAULT_SKIN, by name and
// restyles the Ui at once with the scheme, scale and contrast last given
// to set_theme. Rebuild (return true from the handler, or
// sdlhost.request_rebuild) and the next frame paints every control in it.
// False when no skin has that name; the selection is then unchanged.
use_skin :: proc(ui: ^Ui, name: string) -> bool {
	i := skin_index(ui, name)
	if i < 0 {
		return false
	}
	ui.skin.selected = i
	apply_theme(ui)
	return true
}

// current_skin is the name of the skin that paints: the pinned SKIN_ENV
// skin when there is one, else the one use_skin selected.
current_skin :: proc(ui: ^Ui) -> string {
	return skin_name(ui, active_skin(ui))
}

// skins is the table given to set_skins (the built-in DEFAULT_SKIN is
// not in it).
skins :: proc(ui: ^Ui) -> []Skin {
	return ui.skin.skins
}

// skin_tokens resolves a skin to the token set it paints with at a scheme,
// scale and contrast preference. The variant for scheme is used, or the
// only variant the skin has. With high_contrast (#170) every skin falls
// back to the built-in high-contrast flat tokens of that variant's scheme.
skin_tokens :: proc(skin: Skin, scheme: Scheme, scale: f32 = 1, high_contrast := false) -> Tokens {
	light, has_light := skin.light.?
	dark, has_dark := skin.dark.?
	v: Tokens
	vs := scheme
	switch {
	case scheme == .Light && has_light, scheme == .Dark && !has_dark && has_light:
		v, vs = light, .Light
	case has_dark:
		v, vs = dark, .Dark
	case:
		return tokens(scheme, scale, high_contrast)
	}
	if high_contrast {
		return tokens(vs, scale, true)
	}
	// tokens() sanitises the scale; take its value so a skin and the
	// built-in sets agree on it.
	v.scale = tokens(vs, scale).scale
	v.scheme = vs
	v.high_contrast = false
	return v
}

// skin_palette maps a skin's tokens onto the host's window palette. It is
// where the skin drives the host chrome. TODO(#313): when Palette gains
// chrome_bar_surface, chrome_popup_surface and chrome_highlight_surface,
// fill them here from t.surfaces (surface, surface_raised, and a
// selection face), so a skin restyles menus, popups and dropdowns too.
skin_palette :: proc(t: Tokens) -> dagda.Palette {
	p := palette_of(t)
	return p
}

// --- resolution -------------------------------------------------------------

@(private = "package")
skin_index :: proc(ui: ^Ui, name: string) -> int {
	if name == DEFAULT_SKIN {
		return 0
	}
	for sk, i in ui.skin.skins {
		if sk.name == name {
			return i + 1
		}
	}
	return -1
}

@(private = "package")
skin_name :: proc(ui: ^Ui, i: int) -> string {
	if i <= 0 || i > len(ui.skin.skins) {
		return DEFAULT_SKIN
	}
	return ui.skin.skins[i - 1].name
}

@(private = "package")
active_skin :: proc(ui: ^Ui) -> int {
	if ui.skin.pinned >= 0 {
		return ui.skin.pinned
	}
	return ui.skin.selected
}

// apply_theme sets the tokens and palette from the active skin and the
// remembered theme inputs. With no registered skin this is exactly what
// set_theme always did.
@(private = "package")
apply_theme :: proc(ui: ^Ui) {
	s := &ui.skin
	a := active_skin(ui)
	if a == 0 {
		ui.tokens = tokens(s.scheme, s.scale, s.high_contrast)
	} else {
		ui.tokens = skin_tokens(s.skins[a - 1], s.scheme, s.scale, s.high_contrast)
	}
	if len(s.skins) == 0 {
		ui.palette = palette_of(ui.tokens)
		return
	}
	ui.palette = skin_palette(ui.tokens)
	skin_fill_report(ui)
}

// --- surfaces at paint time -------------------------------------------------

// role_surface returns a role's surface with its lengths scaled to the
// tokens, or nil when the role has none (the flat colour paints).
@(private = "package")
role_surface :: proc(t: Tokens, s: Maybe(dagda.Surface)) -> Maybe(dagda.Surface) {
	f, ok := s.?
	if !ok {
		return nil
	}
	k := t.scale
	if k == 1 {
		return f
	}
	if b, has := f.bevel.?; has {
		b.width *= k
		f.bevel = b
	}
	if sh, has := f.shadow.?; has {
		sh.offset = {sh.offset.x * k, sh.offset.y * k}
		sh.blur *= k
		sh.spread *= k
		f.shadow = sh
	}
	return f
}

// role_base is the colour a role's text is measured against: the
// surface's colour over the flat token (so a translucent or transparent
// surface colour, as an image skin uses, falls back to the token), or the
// token when the role has no surface.
@(private = "package")
role_base :: proc(flat: Color, s: Maybe(dagda.Surface)) -> Color {
	f, ok := s.?
	if !ok || f.color.a == 0 {
		return flat
	}
	if f.color.a == 255 {
		return f.color
	}
	a := f32(f.color.a) / 255
	mix :: proc(top, under: u8, a: f32) -> u8 {
		return u8(f32(top) * a + f32(under) * (1 - a) + 0.5)
	}
	return {mix(f.color.r, flat.r, a), mix(f.color.g, flat.g, a), mix(f.color.b, flat.b, a), 255}
}

// skin_fill_report refreshes what App.skin_report shows dagda verify: the
// registered names, the active one and, for the active tokens, each
// role's text colour against its base colour. Only apps that register a
// skin pay for it, once per set_theme.
@(private = "package")
skin_fill_report :: proc(ui: ^Ui) {
	s := &ui.skin
	t := ui.tokens
	sf := t.surfaces
	pairs := [SKIN_CONTRAST_PAIRS]sdlhost.Skin_Contrast{
		{role = "sheet", text_token = "text", text = t.text, base = role_base(t.sheet, sf.sheet)},
		{role = "sheet", text_token = "text_muted", text = t.text_muted, base = role_base(t.sheet, sf.sheet)},
		{role = "surface", text_token = "text", text = t.text, base = role_base(t.surface, sf.surface)},
		{role = "surface", text_token = "text_muted", text = t.text_muted, base = role_base(t.surface, sf.surface)},
		{role = "surface_raised", text_token = "text", text = t.text, base = role_base(t.surface_raised, sf.surface_raised)},
		{role = "surface_raised", text_token = "text_muted", text = t.text_muted, base = role_base(t.surface_raised, sf.surface_raised)},
		{role = "surface_sunken", text_token = "text", text = t.text, base = role_base(t.surface_sunken, sf.surface_sunken)},
		{role = "surface_sunken", text_token = "text_muted", text = t.text_muted, base = role_base(t.surface_sunken, sf.surface_sunken)},
		{role = "control", text_token = "text", text = t.text, base = role_base(t.control, sf.control)},
		{role = "control_hover", text_token = "text", text = t.text, base = role_base(t.control_hover, sf.control_hover)},
		{role = "control_pressed", text_token = "text", text = t.text, base = role_base(t.control_pressed, sf.control_pressed)},
	}
	s.pairs = pairs
	s.report = {
		active   = skin_name(ui, active_skin(ui)),
		names    = s.names,
		contrast = s.pairs[:],
	}
}
