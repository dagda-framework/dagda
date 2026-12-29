package controls

import "core:fmt"
import "core:math"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// --- events ---------------------------------------------------------------

// Event says what an activation, key or pointer gesture meant to a control.
// The app owns all control state (which tab, which row, the value): it reads
// the event and updates its model, and the next build draws the result.
Event_Kind :: enum u8 {
	None,
	Pressed,       // a button, toolbar item or dialog button
	Toggled,       // checkbox or switch: checked is the new state
	Tab_Selected,  // index of the tab
	Row_Selected,  // item is the row's ID, index its position
	Row_Expanded,  // outline disclosure: item is the row, checked the new expanded state
	Value_Changed, // slider value or split ratio in value
	Dismissed,     // a dialog's cancel: Escape, or its cancel button
}

Event :: struct {
	kind:    Event_Kind,
	control: dagda.Object_Id, // the control the event belongs to (toolbar, list, tabs, dialog...)
	item:    dagda.Object_Id, // the element acted on
	index:   int,
	value:   f32,
	checked: bool,
}

@(private = "package")
Hit_Kind :: enum u8 {
	Button,
	Toggle,
	Tab,
	Row,
	Disclosure,
	Sidebar_Section,
	Slider,
	Divider,
	Dialog_Button,
}

// Hit records, per build, what each interactive element means.
@(private = "package")
Hit :: struct {
	id:         dagda.Object_Id,
	kind:       Hit_Kind,
	control:    dagda.Object_Id,
	index:      int,
	checked:    bool,
	cancel:     bool,       // dialog button that dismisses
	is_default: bool,       // dialog default button activated by Return
	rect:       dagda.Rect, // slider track or split area, canvas units
	value, lo, hi, step: f32,
	vertical:   bool,       // split axis
	owner:      dagda.Object_Id, // the row a disclosure belongs to
	name:       string,          // the control's kind for describe ("Switch"); "" names it by kind
	text:       string,          // its value as shown ("40%"), for describe
	disabled:   bool,            // shown but unavailable: no events
}

@(private = "package")
find_hit :: proc(ui: ^Ui, id: dagda.Object_Id) -> (Hit, bool) {
	for h in ui.hits[:ui.n_hits] {
		if h.id == id {
			return h, true
		}
	}
	return {}, false
}

// activate translates App.handle's .Activate (a click, Space/Enter or a
// driver invoke) on a control element into an Event. ok is false for IDs the
// Ui did not build, so the app can handle its own elements first or after.
activate :: proc(ui: ^Ui, id: dagda.Object_Id) -> (ev: Event, ok: bool) {
	h := find_hit(ui, id) or_return
	if h.disabled {
		return {}, false
	}
	ev = {control = h.control, item = h.id, index = h.index}
	switch h.kind {
	case .Button:
		ev.kind = .Pressed
	case .Dialog_Button:
		ev.kind = h.cancel ? .Dismissed : .Pressed
	case .Toggle:
		ev.kind, ev.checked = .Toggled, !h.checked
	case .Tab:
		ev.kind = .Tab_Selected
	case .Row:
		ev.kind = .Row_Selected
	case .Disclosure:
		ev.kind, ev.checked, ev.item = .Row_Expanded, !h.checked, h.owner
	case .Sidebar_Section:
		ev.kind, ev.checked = .Row_Expanded, !h.checked
	case .Slider, .Divider:
		// Activation alone does not change a value; keys and drags do.
		return {}, false
	}
	return ev, true
}

// key translates an unconsumed key (App.on_key) for the focused control:
// arrows, Home/End and PageUp/PageDown step a focused slider or split
// divider, Escape dismisses the open dialog, Right and Left open and close
// a focused outline row. Left/Right on a tab and Up/Down on a row select the
// neighbour only when the app passes no focus scopes; with them the host
// moves focus and focus_changed selects. focused is the keyboard
// focus (sdlhost.current_focused_button() inside on_key).
key :: proc(ui: ^Ui, k: sdlhost.Key, mods: sdlhost.Key_Mods, focused: sdlhost.Focused_Button) -> (ev: Event, ok: bool) {
	if k == .Escape {
		for i := ui.n_hits - 1; i >= 0; i -= 1 {
			h := ui.hits[i]
			if h.kind == .Dialog_Button && h.cancel {
				return {kind = .Dismissed, control = h.control, item = h.id}, true
			}
		}
		return {}, false
	}
	if k == .Enter && !focused.focused {
		for i := ui.n_hits - 1; i >= 0; i -= 1 {
			h := ui.hits[i]
			if h.kind == .Dialog_Button && h.is_default {
				return {kind = .Pressed, control = h.control, item = h.id}, true
			}
		}
		return {}, false
	}
	if !focused.focused {
		return {}, false
	}
	h := find_hit(ui, focused.id) or_return
	if h.disabled {
		return {}, false
	}
	switch h.kind {
	case .Slider, .Divider:
		span := h.hi - h.lo
		step := h.step > 0 ? h.step : span / 100
		big := max(step, span / 10)
		v := h.value
		up, down: bool
		#partial switch k {
		case .Right: up = h.kind == .Slider || !h.vertical
		case .Left:  down = h.kind == .Slider || !h.vertical
		case .Up:    up = h.kind == .Slider; down = h.kind == .Divider && h.vertical
		case .Down:  down = h.kind == .Slider; up = h.kind == .Divider && h.vertical
		case .PageUp:   v += big
		case .PageDown: v -= big
		case .Home:      v = h.lo
		case .End:       v = h.hi
		case:
			return {}, false
		}
		if up { v += step }
		if down { v -= step }
		v = snap(v, h.lo, h.hi, h.step)
		if v == h.value {
			return {}, false
		}
		return {kind = .Value_Changed, control = h.control, item = h.id, value = v}, true
	case .Tab, .Row:
		if h.kind == .Row && (k == .Left || k == .Right) {
			// Off the list's axis, so these reach on_key even with focus
			// scopes: Right opens a closed outline row, Left closes an open one.
			for d in ui.hits[:ui.n_hits] {
				if d.kind == .Disclosure && d.owner == h.id && d.checked == (k == .Left) {
					return {kind = .Row_Expanded, control = d.control, item = h.id, index = h.index, checked = k == .Right}, true
				}
			}
			return {}, false
		}
		lo_i, hi_i := max(int), min(int)
		for c in ui.hits[:ui.n_hits] {
			if c.kind == h.kind && c.control == h.control {
				lo_i, hi_i = min(lo_i, c.index), max(hi_i, c.index)
			}
		}
		want := h.index
		#partial switch k {
		case .Left:  if h.kind == .Tab { want -= 1 }
		case .Right: if h.kind == .Tab { want += 1 }
		case .Up:    if h.kind == .Row { want -= 1 }
		case .Down:  if h.kind == .Row { want += 1 }
		case .Home:  want = lo_i
		case .End:   want = hi_i
		}
		if want == h.index || want < lo_i || want > hi_i {
			return {}, false
		}
		for c in ui.hits[:ui.n_hits] {
			if c.kind == h.kind && c.control == h.control && c.index == want {
				return {kind = h.kind == .Tab ? .Tab_Selected : .Row_Selected, control = c.control, item = c.id, index = c.index}, true
			}
		}
		return {}, false
	case .Sidebar_Section:
		if (k == .Right && !h.checked) || (k == .Left && h.checked) {
			return {kind = .Row_Expanded, control = h.control, item = h.id, index = h.index, checked = k == .Right}, true
		}
		return {}, false
	case .Button, .Toggle, .Disclosure, .Dialog_Button:
	}
	return {}, false
}

// focus_changed translates App.on_focus_change. With focus scopes the host
// moves focus along a tab strip or list on its arrow keys, so selection
// follows those moves: focus moving to a tab or row that is not selected
// reports .Tab_Selected or .Row_Selected, as activating it would. Entering
// the strip or list (Tab, Shift+Tab, a press) selects nothing: the host
// enters at the member focused last, which need not be the selection if it
// changed another way. Return the event's handling result from
// on_focus_change, to rebuild.
focus_changed :: proc(ui: ^Ui, change: sdlhost.Focus_Change) -> (ev: Event, ok: bool) {
	if !change.entered {
		return {}, false
	}
	if change.is_scope {
		// Scope entries come before the member's, outermost first.
		ui.entering = change.id
		return {}, false
	}
	entering := ui.entering
	ui.entering = 0
	h := find_hit(ui, change.id) or_return
	if h.disabled || (h.kind != .Tab && h.kind != .Row) || h.checked || entering == part_id(h.control, 1) {
		return {}, false
	}
	return {kind = h.kind == .Tab ? .Tab_Selected : .Row_Selected, control = h.control, item = h.id, index = h.index}, true
}

// pointer translates App.on_pointer presses and drags on a slider or split
// divider into a value. Other targets return ok = false.
pointer :: proc(ui: ^Ui, ev: sdlhost.Pointer_Event) -> (out: Event, ok: bool) {
	if !ev.has_target || (ev.phase != .Press && ev.phase != .Move) {
		return {}, false
	}
	h := find_hit(ui, ev.target_id) or_return
	if h.disabled || (h.kind != .Slider && h.kind != .Divider) {
		return {}, false
	}
	r := h.rect
	v: f32
	if h.kind == .Divider && h.vertical {
		v = r.height > 0 ? (ev.point.y - r.y) / r.height : 0
	} else {
		v = r.width > 0 ? (ev.point.x - r.x) / r.width : 0
	}
	if h.kind == .Slider {
		v = h.lo + v * (h.hi - h.lo)
	}
	// A split ratio is the pointer's position itself, held in range.
	v = snap(v, h.lo, h.hi, h.step)
	if v == h.value {
		return {}, false
	}
	return {kind = .Value_Changed, control = h.control, item = h.id, value = v}, true
}

@(private = "package")
snap :: proc(v, lo, hi, step: f32) -> f32 {
	x := clamp(v, min(lo, hi), max(lo, hi))
	if step > 0 {
		x = lo + math.round((x - lo) / step) * step
		x = clamp(x, min(lo, hi), max(lo, hi))
	}
	return x
}

// --- focus scopes (#179) ----------------------------------------------------

// Each control that is one group for the keyboard declares a #179 focus
// scope (dagda.Focus_Scope), which attach hands to App.focus_scopes:
//
//   - a toolbar, a tab strip and a list are Toolbar scopes: one Tab stop, the
//     arrows on their axis (and Home/End) move focus between members, and
//     Tab back in returns to the member last focused, else the initial one
//     (the first item, the selected tab or row);
//   - a dialog is a Modal scope: focus moves to its default button (or the
//     member dialog_member named initial) when it opens, Tab stays inside, presses outside are inert, and focus returns
//     to the opener when it closes. A scope or focusable control built
//     between dialog_begin and dialog_end is a member, so a toolbar in a
//     dialog is a nested Toolbar inside the trap.
Scope :: dagda.Focus_Scope
Scope_Kind :: dagda.Focus_Scope_Kind
Scope_Axis :: dagda.Focus_Axis

// Scope_Ref names a scope opened in this build; the zero value names none.
// A ref to a scope whose control was dropped matches nothing.
Scope_Ref :: struct {
	index, gen: int,
}

@(private = "package")
Scope_Entry :: struct {
	scope:   int,
	id:      dagda.Object_Id,
	initial: bool,
}

// scopes returns the focus scopes declared by the build (the live part of
// App.focus_scopes): members in declaration order, and a scope opened inside
// a dialog listed as a member (a child scope) of the dialog's modal scope.
scopes :: proc(ui: ^Ui) -> []Scope {
	finish_scopes(ui)
	return ui.scopes[:ui.n_scopes]
}

// finish_scopes groups the membership log by scope, keeping declaration
// order within each scope. initial is the last member declared initial.
@(private = "package")
finish_scopes :: proc(ui: ^Ui) {
	n := 0
	for si in 0 ..< ui.n_scopes {
		sc := &ui.scopes[si]
		start := n
		sc.has_initial, sc.initial = false, 0
		for e in ui.scope_log[:ui.n_scope_log] {
			if e.scope != si {
				continue
			}
			ui.scope_members[n] = e.id
			n += 1
			if e.initial {
				sc.initial, sc.has_initial = e.id, true
			}
		}
		sc.members = ui.scope_members[start:n]
	}
}

@(private = "package")
scope_valid :: proc(ui: ^Ui, ref: Scope_Ref) -> bool {
	return ref.gen != 0 && ref.index < ui.n_scopes && ui.scope_gens[ref.index] == ref.gen
}

// scope_open declares a scope. Opened while a dialog is open, the new scope
// becomes a member of the dialog's scope.
@(private = "package")
scope_open :: proc(ui: ^Ui, id: dagda.Object_Id, role: string, kind: Scope_Kind, axis := Scope_Axis.Horizontal) -> Scope_Ref {
	if ui.n_scopes >= len(ui.scopes) {
		full(ui)
		return {}
	}
	enclosing, has_enclosing := innermost_open(ui)
	ui.scope_gen += 1
	ui.scopes[ui.n_scopes] = {id = id, role = role, kind = kind, axis = axis}
	ui.scope_gens[ui.n_scopes] = ui.scope_gen
	ref := Scope_Ref{ui.n_scopes, ui.scope_gen}
	ui.n_scopes += 1
	if has_enclosing {
		scope_log(ui, enclosing.index, id, false)
	}
	return ref
}

@(private = "package")
innermost_open :: proc(ui: ^Ui) -> (Scope_Ref, bool) {
	for i := ui.n_open - 1; i >= 0; i -= 1 {
		if scope_valid(ui, ui.open[i]) {
			return ui.open[i], true
		}
	}
	return {}, false
}

@(private = "package")
scope_log :: proc(ui: ^Ui, index: int, id: dagda.Object_Id, initial: bool) {
	if ui.n_scope_log >= len(ui.scope_log) {
		full(ui)
		return
	}
	ui.scope_log[ui.n_scope_log] = {scope = index, id = id, initial = initial}
	ui.n_scope_log += 1
}

// scope_add makes member part of scope; with no scope (the zero ref), of the
// innermost open dialog, if any, so a checkbox or field built inside a dialog
// is inside its focus trap.
@(private = "package")
scope_add :: proc(ui: ^Ui, scope: Scope_Ref, member: dagda.Object_Id, initial := false) {
	if scope_valid(ui, scope) {
		scope_log(ui, scope.index, member, initial)
	} else if scope.gen == 0 {
		if enclosing, ok := innermost_open(ui); ok {
			scope_log(ui, enclosing.index, member, false)
		}
	}
}

// scope_has_initial reports whether a member of scope was declared initial.
@(private = "package")
scope_has_initial :: proc(ui: ^Ui, scope: Scope_Ref) -> bool {
	if !scope_valid(ui, scope) {
		return false
	}
	for e in ui.scope_log[:ui.n_scope_log] {
		if e.scope == scope.index && e.initial {
			return true
		}
	}
	return false
}

// scope_lists reports whether member is already listed in scope.
@(private = "package")
scope_lists :: proc(ui: ^Ui, scope: Scope_Ref, member: dagda.Object_Id) -> bool {
	for e in ui.scope_log[:ui.n_scope_log] {
		if e.scope == scope.index && e.id == member {
			return true
		}
	}
	return false
}

// scope_set_initial makes member scope's only initial member: it clears any
// earlier initial (a dialog's default button) and marks member's entry,
// adding member if it is not listed yet.
@(private = "package")
scope_set_initial :: proc(ui: ^Ui, scope: Scope_Ref, member: dagda.Object_Id) {
	if !scope_valid(ui, scope) {
		return
	}
	if !scope_lists(ui, scope, member) && ui.n_scope_log >= len(ui.scope_log) {
		full(ui) // change nothing: the default button stays initial
		return
	}
	found := false
	for &e in ui.scope_log[:ui.n_scope_log] {
		if e.scope != scope.index {
			continue
		}
		e.initial = false
		if e.id == member && !found {
			e.initial = true
			found = true
		}
	}
	if !found {
		scope_log(ui, scope.index, member, true)
	}
}

// panel paints a surface with a border: a pane, a card, a group box.
panel :: proc(ui: ^Ui, id: dagda.Object_Id, rect: dagda.Rect, role := "panel") {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	add_shape(ui, id, role, .Rectangle, rect, t.surface, t.border, 1, px(t, t.radius), role_surface(t, t.surfaces.surface))
}

// material_panel draws a surface panel intended to sit over a native window
// material or an active App.material_regions entry (#439). It paints with the
// translucent token when a live window material is active — or when id (or
// explicit region_id) matches an active Material_Region on an otherwise opaque
// window — and reduce_transparency is false, and automatically falls back to
// the readable opaque skin colour otherwise (including headless/--snap runs
// and high contrast). Preserves the skin's role surface (full surface in
// opaque fallback, bevel/shadow over translucent fill when live) and corner
// style, matching panel().
material_panel :: proc(
	ui: ^Ui,
	id: dagda.Object_Id,
	rect: dagda.Rect,
	mat_role := Material_Surface_Role.Surface,
	role := "material.panel",
	radius: f32 = -1,
	region_id: dagda.Object_Id = 0,
) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	fill := material_surface_color(ui, mat_role, region_id != 0 ? region_id : id)
	r := radius >= 0 ? radius : px(t, t.radius)
	raw_surf: Maybe(dagda.Surface)
	switch mat_role {
	case .Sheet:   raw_surf = role_surface(t, t.surfaces.sheet)
	case .Surface: raw_surf = role_surface(t, t.surfaces.surface)
	case .Raised:  raw_surf = role_surface(t, t.surfaces.surface_raised)
	}
	surf: Maybe(dagda.Surface)
	if s, ok := raw_surf.?; ok {
		if fill.a == 255 {
			surf = s
		} else if s.bevel != nil || s.shadow != nil {
			surf = dagda.Surface{
				color  = fill,
				bevel  = s.bevel,
				shadow = s.shadow,
			}
		}
	}
	add_shape(ui, id, role, .Rectangle, rect, fill, t.border, 1, r, surf)
}

// --- button -------------------------------------------------------------

Button_Variant :: enum u8 {
	Standard,      // neutral face with a border
	Primary,       // accent face: the default action
	Danger,        // solid red: the final confirmation of a destructive action
	Quiet,         // no face until hovered: toolbar items and inline actions
	Danger_Subtle, // tinted red: Delete or Remove in ordinary use
}

@(private = "package")
button_style :: proc(t: Tokens, v: Button_Variant, selected := false) -> dagda.Button_Style {
	// Control text is Medium: a label you press reads a step firmer than
	// body text without competing with headings (Semibold).
	s := dagda.Button_Style{corner_radius = px(t, t.radius), font_size = px(t, t.font_control), corner_style = t.corner_style, weight = dagda.Font_Weight.Medium}
	switch v {
	case .Standard:
		s.fill, s.hover, s.pressed, s.border, s.text = t.control, t.control_hover, t.control_pressed, t.control_border, t.text
		// A skin's control faces (#314); nil keeps the colours above.
		if !selected {
			sf := t.surfaces
			s.surface, s.hover_surface = role_surface(t, sf.control), role_surface(t, sf.control_hover)
			s.pressed_surface, s.disabled_surface = role_surface(t, sf.control_pressed), role_surface(t, sf.control_disabled)
		}
	case .Primary:
		s.fill, s.hover, s.pressed, s.border, s.text = t.accent, t.accent_hover, t.accent_pressed, t.accent, t.text_on_accent
	case .Danger:
		s.fill, s.hover, s.pressed, s.border, s.text = t.danger, t.danger_hover, t.danger_pressed, t.danger, t.danger_text
	case .Quiet:
		s.fill, s.hover, s.pressed, s.border, s.text = Color{}, t.hover, t.control_pressed, Color{}, t.text
	case .Danger_Subtle:
		s.fill, s.hover, s.pressed, s.border, s.text = t.danger_subtle, t.danger_subtle_hover, t.danger_subtle_pressed, t.danger_subtle, t.danger_subtle_text
	}
	if selected {
		s.fill, s.hover, s.pressed, s.text = t.selection, t.selection, t.selection, t.selection_text
	}
	// Disabled is the same face, faded, so a disabled Primary still reads as
	// the primary action but plainly unavailable.
	or_clear :: proc(c: Maybe(Color)) -> Color { return c.? or_else Color{} }
	s.disabled_fill, s.disabled_border = fade(or_clear(s.fill), DISABLED_ALPHA), fade(or_clear(s.border), DISABLED_ALPHA)
	s.disabled_text = fade(or_clear(s.text), 130)
	return s
}

// button adds a push button. info is the element a click, Space/Enter or a
// driver invoke activates; activate reports .Pressed with item = info.id.
// A disabled button is drawn faded, is not a Tab stop, offers drivers no
// actions, and reports nothing (docs/disabled-buttons.md).
button :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, text: string, variant := Button_Variant.Standard, disabled := false) {
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 2, 1) {
		return
	}
	s := button_style(ui.tokens, variant)
	if !disabled {
		add_depth(ui, info.id, rect, s, variant)
	}
	add_element(ui, info, .Button, rect, text)
	disable_last(ui, disabled)
	add_button_style(ui, info.id, s)
	add_hit(ui, {id = info.id, kind = .Button, control = info.id, disabled = disabled})
	if !disabled {
		scope_add(ui, {}, info.id)
	}
}

// disable_last marks the element just added disabled (#243) when disabled
// is set.
@(private = "package")
disable_last :: proc(ui: ^Ui, disabled: bool) {
	if disabled && ui.n_elements > 0 {
		ui.elements[ui.n_elements - 1].disabled = true
	}
}

// faded is c as a disabled control paints it: c itself when enabled.
@(private = "package")
faded :: proc(c: Color, disabled: bool) -> Color {
	return disabled ? fade(c, DISABLED_ALPHA) : c
}

// add_depth paints the resting shadow of a solid button (Standard, Primary,
// Danger): a shape the size of the button, under it and in its fill so the
// corners blend, with ID part_id(id, 9). Quiet and tinted buttons sit flat,
// a skin's own control surface keeps its look, and high contrast drops it.
@(private = "package")
add_depth :: proc(ui: ^Ui, id: dagda.Object_Id, rect: dagda.Rect, s: dagda.Button_Style, v: Button_Variant) {
	t := ui.tokens
	if v != .Standard && v != .Primary && v != .Danger {
		return
	}
	if _, skinned := s.surface.?; skinned {
		return
	}
	sh := scale_shadow(t, t.shadow_control)
	fill, _ := s.fill.?
	if fill.a == 0 || !dagda.shadow_valid(sh) {
		return
	}
	radius, _ := s.corner_radius.?
	// Inset one point so the shape's own anti-aliased edge stays under the
	// button's solid face; the spread puts the shadow back where it was.
	d := px(t, 1)
	sh.spread += d
	inner := dagda.Rect{rect.x + d, rect.y + d, max(rect.width - 2 * d, 0), max(rect.height - 2 * d, 0)}
	add_shape(ui, part_id(id, 9), "", .Rectangle, inner, fill, radius = max(radius - d, 0), shadow = sh)
}

// --- toolbar ------------------------------------------------------------

Toolbar :: struct {
	info:   dagda.Object_Info,
	rect:   dagda.Rect,
	x:      f32,
	scope:  Scope_Ref,
	count:  int,
	hidden: int, // items left out because they did not fit
}

// toolbar_begin paints the bar; items then flow left to right inside it.
// The toolbar is one Tab stop with Left/Right between items once #179 lands.
toolbar_begin :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect) -> Toolbar {
	t := ui.tokens
	m := control_begin(ui)
	// The bar is the window's own surface with one divider below it.
	add_shape(ui, info.id, info.role, .Rectangle, rect, t.sheet, surface = role_surface(t, t.surfaces.sheet))
	add_shape(ui, part_id(info.id, 2), "", .Rectangle, {rect.x, rect.y + rect.height - max(px(t, 1), 1), rect.width, max(px(t, 1), 1)}, t.border)
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar)
	if !control_end(ui, m) {
		scope = {}
	}
	return {info = info, rect = rect, x = rect.x + px(t, 6), scope = scope}
}

// toolbar_measure is the width toolbar_button gives an item of this text.
toolbar_measure :: proc(t: Tokens, text: string, width: f32 = 0) -> f32 {
	h := px(t, t.control_h) - px(t, 4)
	return width > 0 ? px(t, width) : max(f32(len(text)) * px(t, t.font_control) * 0.6 + px(t, 20), h)
}

// toolbar_button adds one item. toggled = nil is a command; true/false is a
// toggle item (Bold, a view switch), reported as .Toggled with the new state
// and visible to drivers as "toggle". width 0 sizes it to its text. An item
// that does not fit in the bar is left out (not built, so neither painted nor
// reachable) and counted in hidden; ok is false. Offer what is left out
// another way, such as a menu.
toolbar_button :: proc(ui: ^Ui, tb: ^Toolbar, info: dagda.Object_Info, text: string, toggled: Maybe(bool) = nil, width: f32 = 0, disabled := false) -> (rect: dagda.Rect, ok: bool) {
	t := ui.tokens
	h := px(t, t.control_h) - px(t, 4)
	w := toolbar_measure(t, text, width)
	if tb.hidden > 0 || tb.x + w > tb.rect.x + tb.rect.width - px(t, 6) {
		tb.hidden += 1
		return {}, false
	}
	r := dagda.Rect{tb.x, tb.rect.y + (tb.rect.height - h) / 2, w, h}
	m := control_begin(ui)
	if !room(ui, 1) {
		control_end(ui, m)
		return r, false
	}
	on, is_toggle := toggled.?
	add_element(ui, info, .Button, r, text)
	disable_last(ui, disabled)
	add_button_style(ui, info.id, button_style(t, .Quiet, on))
	if is_toggle {
		add_toggle(ui, info.id, on ? .On : .Off)
		add_hit(ui, {id = info.id, kind = .Toggle, control = tb.info.id, index = tb.count, checked = on, disabled = disabled})
	} else {
		add_hit(ui, {id = info.id, kind = .Button, control = tb.info.id, index = tb.count, disabled = disabled})
	}
	if !disabled {
		scope_add(ui, tb.scope, info.id, tb.count == 0)
	}
	if !control_end(ui, m) {
		return r, false
	}
	tb.x += w + px(t, 4)
	tb.count += 1
	return r, true
}

toolbar_separator :: proc(ui: ^Ui, tb: ^Toolbar) {
	t := ui.tokens
	if tb.hidden > 0 || tb.x + px(t, 9) > tb.rect.x + tb.rect.width {
		return
	}
	x := tb.x + px(t, 2)
	m := control_begin(ui)
	defer control_end(ui, m)
	add_shape(ui, part_id(tb.info.id, 100 + u64(tb.count)), "", .Rectangle, {x, tb.rect.y + px(t, 7), max(px(t, 1), 1), tb.rect.height - px(t, 14)}, t.border)
	tb.x += px(t, 9)
}

toolbar_end :: proc(ui: ^Ui, tb: ^Toolbar) {}

// --- list and outline rows ------------------------------------------------

List :: struct {
	info:    dagda.Object_Info,
	outline: bool, // rows leave room for disclosures and indent by depth
	rect:  dagda.Rect,
	y:     f32,
	scope: Scope_Ref,
	count: int,
}

// list_begin opens a list in rect. The list has no frame of its own: its
// rows sit on whatever is behind it, and only the selected row is tinted.
// Put it in a panel to frame it. outline = true reserves the disclosure
// column so leaves line up under their parents; a flat list leaves it out.
list_begin :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, outline := false) -> List {
	t := ui.tokens
	m := control_begin(ui)
	add_shape(ui, info.id, info.role, .Rectangle, rect, Color{})
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar, .Vertical)
	if !control_end(ui, m) {
		scope = {}
	}
	return {info = info, outline = outline, rect = rect, y = rect.y, scope = scope}
}

// Disclosure says whether a row is an outline parent and if it is open.
Disclosure :: enum u8 {
	None,      // a leaf or a flat list row
	Collapsed,
	Expanded,
}

// list_row adds one row. info.id is the item's identity (never its index):
// activating the row reports .Row_Selected. depth indents outline rows;
// a row with a disclosure also gets a small toggle (ID part_id(row, 1),
// role "<row role>.disclosure") reported as .Row_Expanded. A row that does
// not fit below the list is still built, clipped to nothing visible, so
// drivers keep finding it; put long lists in a scroll container.
//
// A row can also carry a leading detail (a number, in the muted colour, in a
// column leading_w wide), a media slot media_w wide after it for the app to
// draw a thumbnail into (returned as media), a taller height (0 keeps
// row_h), and a check on the selected row.
list_row :: proc(ui: ^Ui, l: ^List, info: dagda.Object_Info, text: string, selected := false, depth := 0, disclosure := Disclosure.None, leading := "", leading_w: f32 = 0, media_w: f32 = 0, height: f32 = 0, check := false) -> (media: dagda.Rect) {
	t := ui.tokens
	h := height > 0 ? px(t, height) : px(t, t.row_h)
	r := dagda.Rect{l.rect.x, l.y, l.rect.width, h}
	l.y += h + px(t, 2)
	m := control_begin(ui)
	if !room(ui, 6, 4) {
		control_end(ui, m)
		return
	}
	indent := px(t, t.indent) * f32(depth)
	text_x := px(t, 10) + indent + (l.outline || disclosure != .None ? px(t, 18) : 0)
	if len(leading) > 0 || leading_w > 0 {
		text_x += px(t, leading_w)
	}
	if media_w > 0 {
		media = {r.x + text_x, r.y + px(t, 5), px(t, media_w), h - px(t, 10)}
		text_x += px(t, media_w) + px(t, 10)
	}
	add_element(ui, info, .Button, r, text)
	st := button_style(t, .Quiet, selected)
	st.align, st.inset, st.corner_radius = .Left, text_x, px(t, t.radius)
	st.font_size = px(t, t.font_body)
	// A row is content, not a command: body weight, Semibold when selected.
	st.weight = selected ? dagda.Font_Weight.Semibold : nil
	add_button_style(ui, info.id, st)
	if len(leading) > 0 {
		lid := part_id(info.id, 4)
		label(ui, {id = lid, role = "list.leading"}, {r.x + px(t, 10) + indent, r.y, max(px(t, leading_w) - px(t, 6), 0), h}, leading, .Caption, .Right)
		if selected {
			ui.label_styles[ui.n_label_styles - 1].style.color = t.selection_text
			ui.label_styles[ui.n_label_styles - 1].style.weight = .Semibold
		}
	}
	if check && selected {
		cz := px(t, 16)
		icon(ui, part_id(info.id, 5), {r.x + r.width - cz - px(t, 12), r.y + (h - cz) / 2, cz, cz}, .Check, .Accent)
	}
	add_hit(ui, {id = info.id, kind = .Row, control = l.info.id, index = l.count, checked = selected})
	scope_add(ui, l.scope, info.id, selected || l.count == 0)
	if disclosure != .None {
		dz := px(t, 18)
		d := dagda.Rect{r.x + px(t, 6) + indent, r.y + (h - dz) / 2, dz, dz}
		did := part_id(info.id, 1)
		open := disclosure == .Expanded
		// The chevron is drawn first and the transparent disclosure button
		// last, so the button (drawn later) takes the hit over the lines.
		cx, cy := d.x + dz / 2, d.y + dz / 2
		a := px(t, 4)
		ink := selected ? t.selection_text : t.text_muted
		if open {
			add_line(ui, part_id(info.id, 2), "", {cx - a, cy - a / 2}, {cx, cy + a / 2}, ink, px(t, 1.6))
			add_line(ui, part_id(info.id, 3), "", {cx, cy + a / 2}, {cx + a, cy - a / 2}, ink, px(t, 1.6))
		} else {
			add_line(ui, part_id(info.id, 2), "", {cx - a / 2, cy - a}, {cx + a / 2, cy}, ink, px(t, 1.6))
			add_line(ui, part_id(info.id, 3), "", {cx + a / 2, cy}, {cx - a / 2, cy + a}, ink, px(t, 1.6))
		}
		add_element(ui, {id = did, role = "list.disclosure"}, .Button, d, "")
		ds := button_style(t, .Quiet)
		ds.hover, ds.pressed, ds.corner_radius = Color{}, Color{}, px(t, 3)
		add_button_style(ui, did, ds)
		add_hit(ui, {id = did, kind = .Disclosure, control = l.info.id, index = l.count, checked = open, owner = info.id})
		add_a11y(ui, {id = did, role = .Button, name = open ? "Collapse" : "Expand"})
		scope_add(ui, {}, did)
	}
	if control_end(ui, m) {
		l.count += 1
	}
	return
}

list_end :: proc(ui: ^Ui, l: ^List) {}

// --- tabs ----------------------------------------------------------------

Tab :: struct {
	info: dagda.Object_Info,
	text: string,
}

// tabs paints a tab strip across the top of rect, each tab as wide as its
// text, over a divider, with a 2-unit underline under the selected tab. It
// returns the content rectangle below the strip, which has no frame of its
// own. Activating a tab, or Left/Right on a focused tab, reports
// .Tab_Selected; the app changes `selected`.
tabs :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, items: []Tab, selected: int) -> dagda.Rect {
	t := ui.tokens
	strip_h := px(t, t.control_h) + px(t, 4)
	content := dagda.Rect{rect.x, rect.y + strip_h + px(t, t.pad), rect.width, max(rect.height - strip_h - px(t, t.pad), 0)}
	m := control_begin(ui)
	defer control_end(ui, m)
	line := max(px(t, 1), 1)
	add_shape(ui, info.id, info.role, .Rectangle, {rect.x, rect.y + strip_h - line, rect.width, line}, t.border)
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar)
	x := rect.x
	for item, i in items {
		w := f32(len(item.text)) * px(t, t.font_control) * 0.6 + px(t, 20)
		r := dagda.Rect{x, rect.y, w, strip_h}
		x += w + px(t, 4)
		if !room(ui, 2, 1) {
			return content
		}
		on := i == selected
		add_element(ui, item.info, .Button, r, item.text)
		st := button_style(t, .Quiet)
		st.corner_radius = px(t, 4)
		// A quiet face on hover, like other quiet controls; the selected
		// tab keeps its underline as the stronger signal.
		st.hover, st.pressed = t.hover, t.control_pressed
		if on {
			st.text = t.text_heading
		} else {
			st.text = t.text_muted
		}
		add_button_style(ui, item.info.id, st)
		add_toggle(ui, item.info.id, on ? .On : .Off)
		add_hit(ui, {id = item.info.id, kind = .Tab, control = info.id, index = i, checked = on})
		scope_add(ui, scope, item.info.id, on)
		if on {
			add_shape(ui, part_id(item.info.id, 1), "", .Rectangle, {r.x + px(t, 4), r.y + r.height - px(t, 2), r.width - px(t, 8), px(t, 2)}, t.accent, radius = px(t, 1))
		}
	}
	return content
}

// --- checkbox and switch ----------------------------------------------------

// checkbox adds a check box with its label; the whole row is the hit target
// and the element drivers see (with "toggle":"on|off|mixed"). Activating it
// reports .Toggled with the new state (mixed toggles to checked). A disabled
// checkbox keeps showing its state, faded, and takes no input.
checkbox :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, text: string, state: dagda.Toggle_State, disabled := false) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 4, 3) {
		return
	}
	box := dense(t, 17, 15)
	b := dagda.Rect{rect.x, rect.y + (rect.height - box) / 2, box, box}
	filled := state != .Off
	d := disabled
	add_shape(ui, part_id(info.id, 1), "", .Rectangle, b, faded(filled ? t.accent : t.surface_sunken, d), faded(filled ? t.accent : t.border_strong, d), px(t, 1), px(t, 4), filled || d ? nil : role_surface(t, t.surfaces.surface_sunken))
	if d {
	} else if filled {
		shape_follows(ui, part_id(info.id, 1), info.id, t.accent_hover, t.accent_hover, t.accent_pressed, t.accent_pressed)
	} else {
		shape_follows(ui, part_id(info.id, 1), info.id, nil, t.text_muted, t.control_pressed, t.text_muted)
	}
	mark := faded(t.text_on_accent, d)
	switch state {
	case .On:
		add_line(ui, part_id(info.id, 2), "", {b.x + box * 0.24, b.y + box * 0.52}, {b.x + box * 0.43, b.y + box * 0.70}, mark, px(t, 2))
		add_line(ui, part_id(info.id, 3), "", {b.x + box * 0.43, b.y + box * 0.70}, {b.x + box * 0.77, b.y + box * 0.32}, mark, px(t, 2))
	case .Mixed:
		add_line(ui, part_id(info.id, 2), "", {b.x + box * 0.27, b.y + box * 0.5}, {b.x + box * 0.73, b.y + box * 0.5}, mark, px(t, 2))
	case .Off:
	}
	add_element(ui, info, .Button, rect, text)
	disable_last(ui, d)
	st := button_style(t, .Quiet)
	st.weight = nil // a toggle's label is body text, not a command
	st.align, st.inset, st.hover, st.pressed = .Left, box + px(t, 10), Color{}, Color{}
	st.font_size = px(t, t.font_body)
	add_button_style(ui, info.id, st)
	add_toggle(ui, info.id, state)
	add_hit(ui, {id = info.id, kind = .Toggle, control = info.id, checked = state == .On, name = "Checkbox", disabled = d})
	if !d {
		scope_add(ui, {}, info.id)
	}
}

// toggle_switch adds an on/off switch with its label, the label leading and
// the switch trailing. Same events, driver view and disabled state as a
// checkbox.
toggle_switch :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, text: string, on: bool, disabled := false) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 3, 2) {
		return
	}
	tw, th := dense(t, 34, 30), dense(t, 20, 18)
	track := dagda.Rect{rect.x + rect.width - tw, rect.y + (rect.height - th) / 2, tw, th}
	d := disabled
	add_shape(ui, part_id(info.id, 1), "", .Rectangle, track, faded(on ? t.accent : t.border_strong, d), radius = th / 2, surface = on || d ? nil : role_surface(t, t.surfaces.surface_sunken))
	if d {
	} else if on {
		shape_follows(ui, part_id(info.id, 1), info.id, t.accent_hover, nil, t.accent_pressed)
	} else {
		shape_follows(ui, part_id(info.id, 1), info.id, t.text_muted, nil, t.text)
	}
	k := th - px(t, 4)
	kx := on ? track.x + track.width - k - px(t, 2) : track.x + px(t, 2)
	add_shape(ui, part_id(info.id, 2), "", .Ellipse, {kx, track.y + px(t, 2), k, k}, d ? t.surface : rgb_white, shadow = d ? {} : scale_shadow(t, t.shadow_thumb))
	add_element(ui, info, .Button, rect, text)
	disable_last(ui, d)
	st := button_style(t, .Quiet)
	st.weight = nil // a toggle's label is body text, not a command
	st.align, st.inset, st.hover, st.pressed = .Left, 0, Color{}, Color{}
	st.font_size = px(t, t.font_body)
	add_button_style(ui, info.id, st)
	add_toggle(ui, info.id, on ? .On : .Off)
	add_hit(ui, {id = info.id, kind = .Toggle, control = info.id, checked = on, name = "Switch", disabled = d})
	if !d {
		scope_add(ui, {}, info.id)
	}
}

// --- slider --------------------------------------------------------------

// slider adds a horizontal slider over [lo, hi] snapped to step (0 = any)
// with its value shown at the trailing end (a label with ID part_id(id, 3)
// and role "<role>.value", so drivers read the value as text). Keys on the
// focused slider and pointer presses/drags report .Value_Changed. A disabled
// slider shows its value, faded, and takes no keys or drags.
slider :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, value, lo, hi: f32, step: f32 = 0, format := "%.0f", disabled := false) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 5, 3) {
		return
	}
	vw := dense(t, 54, 46)
	area := dagda.Rect{rect.x, rect.y, max(rect.width - vw - px(t, 14), 0), rect.height}
	v := snap(value, lo, hi, step)
	frac := hi != lo ? (v - lo) / (hi - lo) : 0
	k := dense(t, 16, 14)
	track_h := dense(t, 5, 4)
	usable := dagda.Rect{area.x + k / 2, area.y, max(area.width - k, 0), area.height}
	ty := rect.y + (rect.height - track_h) / 2
	d := disabled
	add_shape(ui, part_id(info.id, 1), "", .Rectangle, {area.x, ty, area.width, track_h}, faded(t.track, d), radius = track_h / 2, surface = d ? nil : role_surface(t, t.surfaces.surface_sunken))
	add_shape(ui, part_id(info.id, 2), "", .Rectangle, {area.x, ty, usable.x - area.x + usable.width * frac, track_h}, faded(t.accent, d), radius = track_h / 2)
	if !d {
		shape_follows(ui, part_id(info.id, 2), info.id, t.accent_hover, nil, t.accent_pressed)
	}
	thumb := dagda.Rect{usable.x + usable.width * frac - k / 2, rect.y + (rect.height - k) / 2, k, k}
	if d {
		add_shape(ui, part_id(info.id, 4), "", .Ellipse, thumb, t.control_border, faded(t.thumb_border, true), px(t, 1))
	} else {
		add_shape(ui, part_id(info.id, 4), "", .Ellipse, thumb, rgb_white, t.thumb_border, px(t, 1), surface = role_surface(t, t.surfaces.surface_raised), shadow = scale_shadow(t, t.shadow_thumb))
		shape_follows(ui, part_id(info.id, 4), info.id, nil, t.accent, nil, t.accent_pressed)
	}
	// The interactive element covers the track area, transparent.
	add_element(ui, info, .Button, area, "")
	disable_last(ui, d)
	st := button_style(t, .Quiet)
	st.hover, st.pressed = Color{}, Color{}
	add_button_style(ui, info.id, st)
	text := keep_text(ui, fmt.tprintf(format, v))
	add_hit(ui, {id = info.id, kind = .Slider, control = info.id, rect = usable, value = v, lo = lo, hi = hi, step = step, text = text, disabled = d})
	vid := part_id(info.id, 3)
	chip_h := min(px(t, t.control_h), rect.height)
	chip := dagda.Rect{rect.x + rect.width - vw, rect.y + (rect.height - chip_h) / 2, vw, chip_h}
	add_shape(ui, part_id(info.id, 5), "", .Rectangle, chip, t.surface, radius = px(t, t.radius))
	label(ui, {id = vid, role = "slider.value"}, chip, text, .Body, .Center)
	if d && ui.n_label_styles > 0 && ui.label_styles[ui.n_label_styles - 1].id == vid {
		ui.label_styles[ui.n_label_styles - 1].style.color = fade(t.text, DISABLED_ALPHA)
	}
	add_a11y(ui, {id = info.id, role = .Button, name = text})
	if !d {
		scope_add(ui, {}, info.id)
	}
}

// --- split pane ---------------------------------------------------------

// split divides rect at ratio (0..1 of the width, or of the height when
// vertical) with a focusable divider between the panes. Dragging the
// divider or arrow keys on it report .Value_Changed with the new ratio,
// kept within [min_ratio, 1 - min_ratio].
split :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, ratio: f32, vertical := false, min_ratio: f32 = 0.15) -> (first, second: dagda.Rect) {
	t := ui.tokens
	lo := clamp(min_ratio, 0, 0.5)
	r := clamp(ratio, lo, 1 - lo)
	g := px(t, 6)
	d: dagda.Rect
	if vertical {
		at := rect.y + (rect.height - g) * r
		first = {rect.x, rect.y, rect.width, at - rect.y}
		d = {rect.x, at, rect.width, g}
		second = {rect.x, at + g, rect.width, rect.y + rect.height - at - g}
	} else {
		at := rect.x + (rect.width - g) * r
		first = {rect.x, rect.y, at - rect.x, rect.height}
		d = {at, rect.y, g, rect.height}
		second = {at + g, rect.y, rect.x + rect.width - at - g, rect.height}
	}
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 2, 1) {
		return
	}
	line := vertical ? dagda.Rect{d.x, d.y + g / 2 - 0.5, d.width, 1} : dagda.Rect{d.x + g / 2 - 0.5, d.y, 1, d.height}
	add_shape(ui, part_id(info.id, 1), "", .Rectangle, line, t.control_border)
	add_element(ui, info, .Button, d, "")
	st := button_style(t, .Quiet)
	st.corner_radius = 0
	add_button_style(ui, info.id, st)
	add_hit(ui, {id = info.id, kind = .Divider, control = info.id, rect = rect, value = r, lo = lo, hi = 1 - lo, step = 0.01, vertical = vertical})
	add_a11y(ui, {id = info.id, role = .Button, name = keep_text(ui, fmt.tprintf("Divider %.0f%%", r * 100))})
	scope_add(ui, {}, info.id)
	return
}

// --- text input -----------------------------------------------------------

// text_input adds a labelled single-line field: the caption above (ID
// part_id(id, 1), role "<field role>.label" given as "field.label"), the
// editable field itself (info: drivers read and edit its text, and the app
// gets commits through App.on_text_before_commit / its edit source), and,
// when error is not empty, the message below (ID part_id(id, 2), role
// "field.error") with the field outlined in the danger colour. Validation is
// the app's: it decides `error` from `value` in its model. The field is
// control_h + 4 tall whatever rect's height; use field for one without a
// caption, at a height of your choosing.
text_input :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, caption, value: string, placeholder := "", error := "", masked := false, revealed := false, disabled := false) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	cap_h := dense(t, 20, 16)
	gap := dense(t, 4, 2)
	// Field text is at the body size, like every other control's text.
	fh := px(t, t.control_h + 4)
	label(ui, {id = part_id(info.id, 1), role = "field.label"}, {rect.x, rect.y, rect.width, cap_h}, caption, .Caption)
	f := dagda.Rect{rect.x, rect.y + cap_h + gap, rect.width, fh}
	field(ui, info, f, value, placeholder, caption, len(error) > 0, masked, revealed, disabled)
	if len(error) > 0 {
		label(ui, {id = part_id(info.id, 2), role = "field.error"}, {rect.x, f.y + fh + gap, rect.width, cap_h}, error, .Danger)
	}
}

// field adds a bare single-line editable field that fills rect, with no
// caption: a spreadsheet's name box or formula bar, a font size box in a
// toolbar. name is what assistive technology reads for it (put a caption
// beside it, or name it, so a person knows what it is for); invalid outlines
// it in the danger colour. A disabled field shows its value faded and
// cannot be edited (it is not an edit target). look changes its text size
// and colours, or drops the box, for an editable document body or a
// borderless cell.
field :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, value: string, placeholder := "", name := "", invalid := false, masked := false, revealed := false, disabled := false, look := Field_Look{}) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if disabled {
		disabled_field(ui, info, rect, value, name, invalid, masked)
		return
	}
	if look.boxless {
		boxless_field(ui, info, rect, value, placeholder, name, look)
		return
	}
	sunken := role_surface(t, t.surfaces.surface_sunken)
	_, has_sunken := sunken.?
	if !room(ui, has_sunken ? 2 : 1, has_sunken ? 1 : 0) || ui.n_edit_targets >= len(ui.edit_targets) || (masked && ui.n_masked_fields >= len(ui.masked_fields)) {
		full(ui)
		return
	}
	f := rect
	// The host paints the field's box: its fill, one resting edge and a
	// 2-unit focus edge, at the theme's radius (field_box.odin). A skin's
	// sunken surface (#314) paints the face instead, under a transparent
	// field background (#206), and the host still draws the edges.
	field_bg := t.surface_sunken
	if has_sunken {
		add_shape(ui, part_id(info.id, 4), "", .Rectangle, f, t.surface_sunken, radius = px(t, t.radius), surface = sunken)
		field_bg = {}
	}
	add_element(ui, info, .Label, f, value)
	ui.edit_targets[ui.n_edit_targets] = info.id
	ui.n_edit_targets += 1
	add_field_style(ui, {id = info.id, font_size = px(t, look.font_size > 0 ? look.font_size : t.font_body), corner_radius = px(t, t.radius), corner_style = t.corner_style})
	if masked {
		ui.masked_fields[ui.n_masked_fields] = {id = info.id, revealed = revealed}
		ui.n_masked_fields += 1
	}
	if ui.n_field_colors < len(ui.field_colors) {
		// A skin's sunken face (bevel, nine-slice) is its own edge; an error
		// still outlines the field in the danger colour.
		edge := invalid ? t.danger : has_sunken ? Color{} : t.border_strong
		// The edge firms up under the pointer, except an error edge or a
		// skin's own face, which keep their colour.
		hover_edge: Maybe(sdl.Color) = nil
		if !invalid && !has_sunken {
			hover_edge = sdl_color(t.text_muted)
		}
		ink := look.text.? or_else t.text
		if bg, ok := look.background.?; ok {
			field_bg = bg
		}
		ui.field_colors[ui.n_field_colors] = {id = info.id, text = sdl_color(ink), background = sdl_color(field_bg), border = sdl_color(edge), hover_border = hover_edge}
		ui.n_field_colors += 1
	} else {
		full(ui)
	}
	if len(placeholder) > 0 {
		if ui.n_placeholders < len(ui.placeholders) {
			ui.placeholders[ui.n_placeholders] = {id = info.id, text = placeholder, color = sdl_color(t.text_muted)}
			ui.n_placeholders += 1
		} else {
			full(ui)
		}
	}
	scope_add(ui, {}, info.id)
	if len(name) > 0 {
		add_a11y(ui, {id = info.id, role = .Text_Field, name = name})
	}
}

// Field_Look overrides how field draws. Zero values keep the theme's.
Field_Look :: struct {
	font_size:  f32,          // canvas units before scale; 0 is font_body
	text:       Maybe(Color), // the value's colour
	background: Maybe(Color), // the fill; with boxless, what the text sits on
	boxless:    bool,         // no box, edge or focus edge: text on the page
}

// boxless_field is an edit target with no box: the host draws only the
// text, caret and selection, over look.background (transparent if unset).
@(private = "file")
boxless_field :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, value, placeholder, name: string, look: Field_Look) {
	t := ui.tokens
	if !room(ui, 1, 0) || ui.n_edit_targets >= len(ui.edit_targets) || ui.n_field_colors >= len(ui.field_colors) || ui.n_field_styles >= len(ui.field_styles) || (len(placeholder) > 0 && ui.n_placeholders >= len(ui.placeholders)) {
		full(ui)
		return
	}
	add_element(ui, info, .Label, rect, value)
	ui.edit_targets[ui.n_edit_targets] = info.id
	ui.n_edit_targets += 1
	add_field_style(ui, {id = info.id, font_size = px(t, look.font_size > 0 ? look.font_size : t.font_body), box = .None})
	ui.field_colors[ui.n_field_colors] = {id = info.id, text = sdl_color(look.text.? or_else t.text), background = sdl_color(look.background.? or_else Color{})}
	ui.n_field_colors += 1
	if len(placeholder) > 0 {
		ui.placeholders[ui.n_placeholders] = {id = info.id, text = placeholder, color = sdl_color(t.text_muted)}
		ui.n_placeholders += 1
	}
	scope_add(ui, {}, info.id)
	if len(name) > 0 {
		add_a11y(ui, {id = info.id, role = .Text_Field, name = name})
	}
}

// disabled_field paints a field that cannot be edited: the host draws and
// styles only fields that are edit targets, so the box is a faded shape
// and the value a label at the field's text size and inset. A masked value
// shows as dots.
@(private = "file")
disabled_field :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, value, name: string, invalid, masked: bool) {
	t := ui.tokens
	if !room(ui, 2, 1) {
		return
	}
	edge := invalid ? t.danger : t.border_strong
	add_shape(ui, part_id(info.id, 4), "", .Rectangle, rect, fade(t.surface_sunken, DISABLED_ALPHA), fade(edge, DISABLED_ALPHA), max(px(t, 1), 1), px(t, t.radius))
	shown := value
	if masked {
		dots := make([]u8, 3 * len(value), context.temp_allocator)
		n := 0
		for _ in value {
			n += copy(dots[n:], "\u2022")
		}
		shown = keep_text(ui, string(dots[:n]))
	}
	add_element(ui, info, .Label, rect, shown)
	add_label_style(ui, info.id, {box = .None, color = fade(t.text, DISABLED_ALPHA), font_size = px(t, t.font_body), align = .Left, valign = .Middle})
	// A field style marks it as a field for describe; the host reads field
	// styles only for edit targets, so it changes nothing on screen.
	add_field_style(ui, {id = info.id, font_size = px(t, t.font_body), corner_radius = px(t, t.radius), corner_style = t.corner_style})
	if len(name) > 0 {
		add_a11y(ui, {id = info.id, role = .Text_Field, name = name})
	}
}

// DISABLED_ALPHA is how much of a disabled control's paint shows (of 255):
// the same face, plainly unavailable.
DISABLED_ALPHA :: 110

// fade is c with its alpha scaled by a (of 255).
fade :: proc(c: Color, a: u8) -> Color {
	return {c.r, c.g, c.b, u8(u32(c.a) * u32(a) / 255)}
}

@(private = "package")
rgb_white :: Color{255, 255, 255, 255}

@(private = "package")
sdl_color :: proc(c: Color) -> Maybe(sdl.Color) {
	return sdl.Color{c.r, c.g, c.b, c.a}
}
