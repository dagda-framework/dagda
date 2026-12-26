package controls

import "core:mem"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// A Ui builds controls into app-owned, fixed-capacity tables. The host
// borrows every App table once, at startup, with a fixed length (see
// sdlhost.App), so the Ui allocates them once in ui_init, hands them to the
// App in attach, refills them in every canvas build between ui_begin and
// ui_end, and fills the unused slots with entries the host ignores.
//
// IDs: the element a person or a driver acts on always carries the
// Object_Info the app passed (a button's ID, a row's item ID, a field's ID).
// Parts that only paint (backgrounds, tracks, check marks) and secondary
// labels get IDs derived from their control's ID with part_id, so they are
// as stable as the control. The app keeps its own IDs distinct from these;
// dagda.resolve rejects a frame with a duplicate ID, so a clash is loud.
Ui :: struct {
	tokens:  Tokens,
	palette: dagda.Palette,
	size:    dagda.Size,

	// An ID that never names an element: padding for tables whose
	// entries are matched by ID (graphics, edit targets, accessibility).
	reserved_id: dagda.Object_Id,

	elements:      []dagda.Canvas_Element,
	graphics:      []sdlhost.Graphic,
	label_styles:  []dagda.Label_Style_Entry,
	button_styles: []dagda.Button_Style_Entry,
	toggles:       []dagda.Toggle_Button,
	edit_targets:  []dagda.Object_Id,
	field_colors:  []sdlhost.Field_Editing_Colors,
	placeholders:  []sdlhost.Text_Placeholder,
	text_families: []dagda.Text_Family_Entry, // labels in the Mono style
	a11y:          []sdlhost.Accessibility_Node,
	hits:          []Hit,
	scopes:        []Scope,
	scope_gens:    []int,          // scope_gen at scope_open, per scope
	scope_log:     []Scope_Entry,  // memberships in declaration order
	scope_members: []dagda.Object_Id, // scope_log grouped by scope (finish_scopes)

	n_elements, n_graphics, n_label_styles, n_button_styles, n_toggles: int,
	n_edit_targets, n_field_colors, n_placeholders, n_a11y, n_hits: int,
	n_scopes, n_scope_log, n_open: int,
	n_text_families: int,
	// The monospace family registered for the Mono style (attach), when one
	// of MONO_FONT_PATHS exists.
	mono_family: [1]sdlhost.Font_Family,
	has_mono:    bool,
	scope_gen: int,
	// Scopes that enclose what is built next (open dialogs), innermost last.
	open: [8]Scope_Ref,
	// A table ran out of room inside the control being admitted.
	failed: bool,
	// The scope focus last entered (focus_changed), until its member's change.
	entering: dagda.Object_Id,

	// Text the Ui formats itself (slider values), double-buffered so the
	// previous frame's strings stay valid while the next one is built.
	text:      [2][]u8,
	text_used: int,
	text_side: int,

	// A control that ran out of room in any table is dropped whole, in every
	// table, never half-built; overflow says so (and ui_end leaves the canvas
	// as built so far).
	overflow: bool,

	allocator: mem.Allocator,

	// Registered skins and the theme inputs (#314, skin.odin).
	skin: Skin_State,

	// Masked password fields (#347).
	masked_fields:   []dagda.Masked_Field,
	n_masked_fields: int,

	// Per-field text/box styles (#355) and virtualized scroll containers (#437).
	field_styles:             []dagda.Field_Style,
	n_field_styles:           int,
	scroll_containers:        []dagda.Scroll_Container,
	n_scroll_containers:      int,
	scroll_children:          []dagda.Object_Id,
	n_scroll_children:        int,
	// App-owned tables preserved and merged alongside kit entries when attach()
	// sees non-empty App.field_styles or App.scroll_containers.
	app_field_styles:         []dagda.Field_Style,
	merged_field_styles:      []dagda.Field_Style,
	app_scroll_containers:    []dagda.Scroll_Container,
	merged_scroll_containers: []dagda.Scroll_Container,
}

Capacity :: struct {
	elements:          int,
	graphics:          int,
	styles:            int, // label and button style entries each
	toggles:           int,
	edit_targets:      int,
	scopes:            int,
	scope_members:     int,
	text_bytes:        int,
	scroll_containers: int,
	scroll_children:   int,
}

DEFAULT_CAPACITY :: Capacity{
	elements          = 1024,
	graphics          = 512,
	styles            = 512,
	toggles           = 128,
	edit_targets      = 64,
	scopes            = 32,
	scope_members     = 512,
	text_bytes        = 8192,
	scroll_containers = 16,
	scroll_children   = 512,
}

// DEFAULT_RESERVED_ID is the reserved ID unless the app chooses another.
DEFAULT_RESERVED_ID :: dagda.Object_Id(0xDA6D_A0C0_FFFF_FFFF)

ui_init :: proc(ui: ^Ui, scheme: Scheme, scale: f32 = 1, capacity := DEFAULT_CAPACITY, reserved_id := DEFAULT_RESERVED_ID, allocator := context.allocator) -> bool {
	ui^ = {}
	ui.allocator = allocator
	ui.reserved_id = reserved_id
	c := capacity
	ok := true
	alloc :: proc(ok: ^bool, $T: typeid, n: int, a: mem.Allocator) -> []T {
		s, err := make([]T, max(n, 1), a)
		if err != nil {
			ok^ = false
		}
		return s
	}
	ui.elements = alloc(&ok, dagda.Canvas_Element, c.elements, allocator)
	ui.graphics = alloc(&ok, sdlhost.Graphic, c.graphics, allocator)
	ui.label_styles = alloc(&ok, dagda.Label_Style_Entry, c.styles, allocator)
	ui.button_styles = alloc(&ok, dagda.Button_Style_Entry, c.styles, allocator)
	ui.toggles = alloc(&ok, dagda.Toggle_Button, c.toggles, allocator)
	ui.edit_targets = alloc(&ok, dagda.Object_Id, c.edit_targets, allocator)
	ui.masked_fields = alloc(&ok, dagda.Masked_Field, c.edit_targets, allocator)
	ui.field_styles = alloc(&ok, dagda.Field_Style, c.edit_targets, allocator)
	ui.field_colors = alloc(&ok, sdlhost.Field_Editing_Colors, c.edit_targets, allocator)
	ui.placeholders = alloc(&ok, sdlhost.Text_Placeholder, c.edit_targets, allocator)
	ui.text_families = alloc(&ok, dagda.Text_Family_Entry, c.styles, allocator)
	ui.scroll_containers = alloc(&ok, dagda.Scroll_Container, c.scroll_containers > 0 ? c.scroll_containers : DEFAULT_CAPACITY.scroll_containers, allocator)
	ui.scroll_children = alloc(&ok, dagda.Object_Id, c.scroll_children > 0 ? c.scroll_children : DEFAULT_CAPACITY.scroll_children, allocator)
	ui.a11y = alloc(&ok, sdlhost.Accessibility_Node, c.elements, allocator)
	ui.hits = alloc(&ok, Hit, c.elements, allocator)
	ui.scopes = alloc(&ok, Scope, c.scopes, allocator)
	ui.scope_gens = alloc(&ok, int, c.scopes, allocator)
	ui.scope_log = alloc(&ok, Scope_Entry, c.scope_members, allocator)
	ui.scope_members = alloc(&ok, dagda.Object_Id, c.scope_members, allocator)
	ui.text[0] = alloc(&ok, u8, c.text_bytes, allocator)
	ui.text[1] = alloc(&ok, u8, c.text_bytes, allocator)
	if !ok {
		ui_destroy(ui)
		return false
	}
	for path in MONO_FONT_PATHS {
		if os.exists(path) {
			ui.mono_family[0] = {name = MONO_FAMILY, regular = path}
			ui.has_mono = true
			break
		}
	}
	skin_state_init(&ui.skin)
	set_theme(ui, scheme, scale)
	pad_tables(ui)
	return true
}

ui_destroy :: proc(ui: ^Ui) {
	a := ui.allocator
	delete(ui.elements, a)
	delete(ui.graphics, a)
	delete(ui.label_styles, a)
	delete(ui.button_styles, a)
	delete(ui.toggles, a)
	delete(ui.edit_targets, a)
	delete(ui.masked_fields, a)
	delete(ui.field_styles, a)
	delete(ui.field_colors, a)
	delete(ui.placeholders, a)
	delete(ui.text_families, a)
	delete(ui.scroll_containers, a)
	delete(ui.scroll_children, a)
	delete(ui.merged_field_styles, a)
	delete(ui.merged_scroll_containers, a)
	delete(ui.a11y, a)
	delete(ui.hits, a)
	delete(ui.scopes, a)
	delete(ui.scope_members, a)
	delete(ui.scope_log, a)
	delete(ui.scope_gens, a)
	delete(ui.text[0], a)
	delete(ui.text[1], a)
	skin_state_destroy(&ui.skin, a)
	ui^ = {}
}

// set_theme switches the tokens and the palette the host reads through
// App.palette. Call it on the host thread (a handler or the builder) and
// rebuild; nothing else changes, so focus and text sessions survive.
// With a skin selected (use_skin), the scheme picks the skin's variant
// and high_contrast falls back to the built-in high-contrast tokens.
set_theme :: proc(ui: ^Ui, scheme: Scheme, scale: f32 = 1, high_contrast := false) {
	ui.skin.scheme, ui.skin.scale, ui.skin.high_contrast = scheme, scale, high_contrast
	apply_theme(ui)
}

// set_density sets how tightly controls are set (Density) and keeps it
// through later set_theme, follow_system and use_skin calls. Call it on the
// host thread and rebuild.
set_density :: proc(ui: ^Ui, density: Density) {
	ui.skin.density = density
	apply_theme(ui)
}

// follow_system sets the theme from the system appearance (#170): its light
// or dark scheme and its contrast preference, at the given scale. Call it
// from the canvas builder (or on_appearance) while the app has no explicit
// theme of its own; an app that picks a scheme calls set_theme instead, and
// the system no longer moves it. The Ui's palette is App.palette, which the
// host paints over the system's own colours, so the window always matches
// the controls.
follow_system :: proc(ui: ^Ui, scale: f32 = 1) {
	a := sdlhost.system_appearance()
	set_theme(ui, scheme_for(a), scale, a.contrast == .High)
}

// material_surface_color returns the translucent fill for role when the live
// host window has an active native material (or when region_id matches an
// active App.material_regions entry, or active_material != .None is supplied
// explicitly) and reduce_transparency is false, or the readable opaque skin
// colour otherwise (including headless/--snap and high contrast).
//
// On a region-only opaque window (window_material == .None with active
// App.material_regions), pass region_id matching Material_Region.id so that
// region receives its translucent fill while unrelated panels stay opaque. For
// explicit-bounds regions without a matching ID, either set Material_Region.id
// and pass region_id, or check sdlhost.window_material_regions_active() and
// pass active_material.
material_surface_color :: proc(
	ui: ^Ui,
	role: Material_Surface_Role,
	region_id: dagda.Object_Id = 0,
	active_material: dagda.Window_Material = .None,
) -> Color {
	mat := active_material
	if mat == .None {
		mat = region_id != 0 ? sdlhost.window_material_for_region(region_id) : sdlhost.window_material_active()
	}
	return material_color(ui.tokens, role, mat, sdlhost.reduce_transparency())
}

// attach points the App's tables at the Ui. Call it once before
// sdlhost.run; the App keeps these slice descriptors for the run. It turns
// on text editing for the Ui's fields and leaves every other App field as
// the app set it.
attach :: proc(ui: ^Ui, app: ^sdlhost.App) {
	app.graphics = ui.graphics
	app.label_styles = ui.label_styles
	app.button_styles = ui.button_styles
	app.toggle_buttons = ui.toggles
	app.editable_text_targets = ui.edit_targets
	app.masked_fields = ui.masked_fields
	if len(app.field_styles) == 0 {
		delete(ui.merged_field_styles, ui.allocator)
		ui.merged_field_styles = nil
		ui.app_field_styles = nil
		app.field_styles = ui.field_styles
	} else if raw_data(app.field_styles) != raw_data(ui.field_styles) &&
	          (len(ui.merged_field_styles) == 0 || raw_data(app.field_styles) != raw_data(ui.merged_field_styles)) {
		delete(ui.merged_field_styles, ui.allocator)
		ui.app_field_styles = app.field_styles
		merged, err := make([]dagda.Field_Style, len(ui.app_field_styles) + len(ui.field_styles), ui.allocator)
		if err == nil {
			ui.merged_field_styles = merged
			app.field_styles = ui.merged_field_styles
		}
	}
	app.field_editing_colors = ui.field_colors
	app.text_placeholders = ui.placeholders
	// Mono labels name MONO_FAMILY. An app that brings its own tables keeps
	// them, and Mono labels then draw in its family of that name, if any.
	if len(app.text_families) == 0 {
		app.text_families = ui.text_families
	}
	if len(app.font_families) == 0 && ui.has_mono {
		app.font_families = ui.mono_family[:]
	}
	if len(app.scroll_containers) == 0 {
		delete(ui.merged_scroll_containers, ui.allocator)
		ui.merged_scroll_containers = nil
		ui.app_scroll_containers = nil
		app.scroll_containers = ui.scroll_containers
	} else if raw_data(app.scroll_containers) != raw_data(ui.scroll_containers) &&
	          (len(ui.merged_scroll_containers) == 0 || raw_data(app.scroll_containers) != raw_data(ui.merged_scroll_containers)) {
		delete(ui.merged_scroll_containers, ui.allocator)
		ui.app_scroll_containers = app.scroll_containers
		merged, err := make([]dagda.Scroll_Container, len(ui.app_scroll_containers) + len(ui.scroll_containers), ui.allocator)
		if err == nil {
			ui.merged_scroll_containers = merged
			app.scroll_containers = ui.merged_scroll_containers
		}
	}
	sync_merged_tables(ui)
	app.accessibility_nodes = ui.a11y
	app.palette = &ui.palette
	app.focus_scopes = ui.scopes
	app.text_edit.enabled = true
	// What dagda verify reads about skins; the host writes it only once a
	// skin is registered.
	app.skin_report = &ui.skin.report
}

// ui_begin starts a build for a canvas of the given size (normally
// sdlhost.current_viewport(), so one canvas unit is one window point).
ui_begin :: proc(ui: ^Ui, size: dagda.Size) {
	ui.size = size
	ui.n_elements, ui.n_graphics, ui.n_label_styles, ui.n_button_styles = 0, 0, 0, 0
	ui.n_toggles, ui.n_edit_targets, ui.n_field_colors, ui.n_placeholders = 0, 0, 0, 0
	ui.n_a11y, ui.n_hits, ui.n_scopes, ui.n_scope_log, ui.n_open = 0, 0, 0, 0, 0
	ui.n_masked_fields, ui.n_field_styles, ui.n_scroll_containers, ui.n_scroll_children = 0, 0, 0, 0
	ui.n_text_families = 0
	ui.overflow, ui.failed = false, false
	ui.text_side = 1 - ui.text_side
	ui.text_used = 0
}

// ui_end pads the tables and returns the canvas to give the host. A skin
// with a sheet surface paints it under everything built (sheet_id).
ui_end :: proc(ui: ^Ui) -> dagda.Canvas {
	if _, ok := ui.tokens.surfaces.sheet.?; ok {
		add_sheet(ui)
	}
	finish_scopes(ui)
	pad_tables(ui)
	return {size = ui.size, elements = ui.elements[:ui.n_elements]}
}

@(private = "package")
pad_tables :: proc(ui: ^Ui) {
	r := ui.reserved_id
	for &g in ui.graphics[ui.n_graphics:] { g = {id = r} }
	for &e in ui.label_styles[ui.n_label_styles:] { e = {id = r} }
	for &e in ui.button_styles[ui.n_button_styles:] { e = {id = r} }
	for &e in ui.toggles[ui.n_toggles:] { e = {id = r} }
	for &e in ui.edit_targets[ui.n_edit_targets:] { e = r }
	for &e in ui.masked_fields[ui.n_masked_fields:] { e = {id = r} }
	for &e in ui.field_styles[ui.n_field_styles:] { e = {id = r} }
	for &e in ui.field_colors[ui.n_field_colors:] { e = {id = r} }
	for &e in ui.placeholders[ui.n_placeholders:] { e = {id = r} }
	for &e in ui.text_families[ui.n_text_families:] { e = {id = r} }
	for &e in ui.scroll_containers[ui.n_scroll_containers:] { e = {id = r} }
	for &e in ui.a11y[ui.n_a11y:] { e = {id = r} }
	// Unused scopes name no element and list no members: never live.
	for &e in ui.scopes[ui.n_scopes:] { e = {id = r} }
	sync_merged_tables(ui)
}

@(private = "file")
sync_merged_tables :: proc(ui: ^Ui) {
	r := ui.reserved_id
	if len(ui.merged_field_styles) > 0 {
		n_app := len(ui.app_field_styles)
		copy(ui.merged_field_styles[:n_app], ui.app_field_styles)
		copy(ui.merged_field_styles[n_app:n_app + ui.n_field_styles], ui.field_styles[:ui.n_field_styles])
		for &e in ui.merged_field_styles[n_app + ui.n_field_styles:] {
			e = {id = r}
		}
	}
	if len(ui.merged_scroll_containers) > 0 {
		n_app := len(ui.app_scroll_containers)
		copy(ui.merged_scroll_containers[:n_app], ui.app_scroll_containers)
		copy(ui.merged_scroll_containers[n_app:n_app + ui.n_scroll_containers], ui.scroll_containers[:ui.n_scroll_containers])
		for &e in ui.merged_scroll_containers[n_app + ui.n_scroll_containers:] {
			e = {id = r}
		}
	}
}

// part_id derives the ID of a painted part of a control from the control's
// ID: stable as long as the control's ID is, and spread over the 64-bit space
// (SplitMix64) so it does not land on the app's small sequential IDs.
part_id :: proc(owner: dagda.Object_Id, part: u64) -> dagda.Object_Id {
	z := u64(owner) + 0x9E37_79B9_7F4A_7C15 * (part + 1)
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return dagda.Object_Id(z ~ (z >> 31))
}

// --- admission: a control is built whole or not at all -------------------

// Mark is the state of every table before a control starts.
@(private = "package")
Mark :: struct {
	n:           [19]int,
	prev_failed: bool,
}

@(private = "package")
counts :: proc(ui: ^Ui) -> [19]int {
	return {
		ui.n_elements, ui.n_graphics, ui.n_label_styles, ui.n_button_styles, ui.n_toggles,
		ui.n_edit_targets, ui.n_field_colors, ui.n_placeholders, ui.n_a11y, ui.n_hits,
		ui.n_scopes, ui.n_scope_log, ui.n_open, ui.text_used, ui.n_masked_fields,
		ui.n_field_styles, ui.n_scroll_containers, ui.n_scroll_children, ui.n_text_families,
	}
}

// control_begin starts admitting one control. Controls nest (a slider builds
// a label): an inner failure fails the outer control too.
@(private = "package")
control_begin :: proc(ui: ^Ui) -> Mark {
	m := Mark{n = counts(ui), prev_failed = ui.failed}
	ui.failed = false
	return m
}

// control_end keeps the control if every table had room for all of it, and
// otherwise removes everything it added from every table. ok says which.
@(private = "package")
control_end :: proc(ui: ^Ui, m: Mark) -> (ok: bool) {
	failed := ui.failed
	if failed {
		n := m.n
		ui.n_elements, ui.n_graphics, ui.n_label_styles, ui.n_button_styles, ui.n_toggles = n[0], n[1], n[2], n[3], n[4]
		ui.n_edit_targets, ui.n_field_colors, ui.n_placeholders, ui.n_a11y, ui.n_hits = n[5], n[6], n[7], n[8], n[9]
		ui.n_scopes, ui.n_scope_log, ui.n_open, ui.text_used, ui.n_masked_fields = n[10], n[11], n[12], n[13], n[14]
		ui.n_field_styles, ui.n_scroll_containers, ui.n_scroll_children = n[15], n[16], n[17]
		ui.n_text_families = n[18]
		ui.overflow = true
	}
	ui.failed = m.prev_failed || failed
	return !failed
}

// full records that a table had no room for the control being admitted.
@(private = "package")
full :: proc(ui: ^Ui) {
	ui.failed = true
	ui.overflow = true
}

// --- table appends; each calls full when out of room ---

@(private = "package")
room :: proc(ui: ^Ui, elements: int, graphics := 0) -> bool {
	if ui.n_elements + elements > len(ui.elements) || ui.n_graphics + graphics > len(ui.graphics) || ui.n_hits + elements > len(ui.hits) {
		full(ui)
		return false
	}
	return true
}

@(private = "package")
add_element :: proc(ui: ^Ui, info: dagda.Object_Info, kind: dagda.Element_Kind, rect: dagda.Rect, text := "", focus: dagda.Canvas_Focus = .Auto) {
	if ui.n_elements >= len(ui.elements) {
		full(ui)
		return
	}
	ui.elements[ui.n_elements] = {info = info, kind = kind, text = text, bounds = rect, focus = focus}
	ui.n_elements += 1
}

// add_shape adds a painted rectangle, rounded rectangle or ellipse. A
// surface (a skin's role surface, #314) paints the face instead of fill;
// nil paints fill exactly as before.
@(private = "package")
add_shape :: proc(ui: ^Ui, id: dagda.Object_Id, role: string, kind: dagda.Element_Kind, rect: dagda.Rect, fill: Color, stroke: Color = {}, stroke_width: f32 = 0, radius: f32 = 0, surface: Maybe(dagda.Surface) = nil, shadow: dagda.Shadow = {}) {
	if ui.n_graphics >= len(ui.graphics) {
		full(ui)
		return
	}
	add_element(ui, {id = id, role = role}, kind, rect)
	// Keep full capsules (r >= min(w, h)/2, such as switch & slider tracks)
	// circular so pill ends stay round and slider fills never poke past tracks.
	min_side := min(rect.width, rect.height)
	is_capsule := radius > 0 && min_side > 0 && radius >= min_side * 0.5 - 0.5
	cs := (kind == .Rectangle && !is_capsule) ? ui.tokens.corner_style : dagda.Corner_Style.Circular
	ui.graphics[ui.n_graphics] = {
		id            = id,
		fill          = fill,
		stroke        = stroke,
		stroke_width  = stroke_width,
		corner_radius = radius,
		shadow        = shadow,
		surface       = surface,
		corner_style  = cs,
	}
	ui.n_graphics += 1
}

// shape_follows makes the shape just added with add_shape (id) answer the
// pointer over control: hover_* while control is hovered, pressed_* while it
// is pressed (falling back to hover_*). nil keeps the resting colour. A
// checkbox's box, a switch's track and a slider's thumb use it, so the part
// a person looks at reacts while the whole row is the hit target.
@(private = "package")
shape_follows :: proc(ui: ^Ui, id, control: dagda.Object_Id, hover_fill: Maybe(Color) = nil, hover_stroke: Maybe(Color) = nil, pressed_fill: Maybe(Color) = nil, pressed_stroke: Maybe(Color) = nil) {
	if ui.n_graphics == 0 || ui.graphics[ui.n_graphics - 1].id != id {
		return
	}
	g := &ui.graphics[ui.n_graphics - 1]
	g.state_of = control
	g.hover_fill, g.hover_stroke = hover_fill, hover_stroke
	g.pressed_fill, g.pressed_stroke = pressed_fill, pressed_stroke
}

// sheet_id is the ID of the sheet a skin's sheet surface paints.
sheet_id :: proc(ui: ^Ui) -> dagda.Object_Id {
	return part_id(ui.reserved_id, 1)
}

// add_sheet puts the sheet surface first, under everything built so far.
@(private = "package")
add_sheet :: proc(ui: ^Ui) {
	if ui.n_elements >= len(ui.elements) || ui.n_graphics >= len(ui.graphics) {
		ui.overflow = true
		return
	}
	t := ui.tokens
	copy(ui.elements[1:ui.n_elements + 1], ui.elements[:ui.n_elements])
	id := sheet_id(ui)
	ui.elements[0] = {info = {id = id, role = "sheet"}, kind = .Rectangle, bounds = {0, 0, ui.size.width, ui.size.height}}
	ui.n_elements += 1
	ui.graphics[ui.n_graphics] = {id = id, fill = t.sheet, surface = role_surface(t, t.surfaces.sheet)}
	ui.n_graphics += 1
}

// add_line adds a stroke from start to end, both in canvas units.
@(private = "package")
add_line :: proc(ui: ^Ui, id: dagda.Object_Id, role: string, a, b: dagda.Point, color: Color, width: f32) {
	if ui.n_graphics >= len(ui.graphics) {
		full(ui)
		return
	}
	// Pad the box by the stroke so the host's clip, which is the element's
	// box, covers the whole stroke even for a horizontal or vertical line.
	m := max(width, 1)
	x0, y0 := min(a.x, b.x) - m, min(a.y, b.y) - m
	w, h := abs(b.x - a.x) + 2 * m, abs(b.y - a.y) + 2 * m
	add_element(ui, {id = id, role = role}, .Line, {x0, y0, w, h})
	ui.graphics[ui.n_graphics] = {
		id = id, stroke = color, stroke_width = width,
		start = {(a.x - x0) / w, (a.y - y0) / h},
		end = {(b.x - x0) / w, (b.y - y0) / h},
	}
	ui.n_graphics += 1
}

@(private = "package")
add_label_style :: proc(ui: ^Ui, id: dagda.Object_Id, style: dagda.Label_Style) {
	if ui.n_label_styles >= len(ui.label_styles) {
		full(ui)
		return
	}
	ui.label_styles[ui.n_label_styles] = {id = id, style = style}
	ui.n_label_styles += 1
}

@(private = "package")
add_button_style :: proc(ui: ^Ui, id: dagda.Object_Id, style: dagda.Button_Style) {
	if ui.n_button_styles >= len(ui.button_styles) {
		full(ui)
		return
	}
	ui.button_styles[ui.n_button_styles] = {id = id, style = style}
	ui.n_button_styles += 1
}

@(private = "package")
add_toggle :: proc(ui: ^Ui, id: dagda.Object_Id, state: dagda.Toggle_State) {
	if ui.n_toggles >= len(ui.toggles) {
		full(ui)
		return
	}
	ui.toggles[ui.n_toggles] = {id = id, state = state}
	ui.n_toggles += 1
}

@(private = "package")
add_a11y :: proc(ui: ^Ui, node: sdlhost.Accessibility_Node) {
	if ui.n_a11y >= len(ui.a11y) {
		full(ui)
		return
	}
	ui.a11y[ui.n_a11y] = node
	ui.n_a11y += 1
}

@(private = "package")
add_hit :: proc(ui: ^Ui, hit: Hit) {
	if ui.n_hits >= len(ui.hits) {
		full(ui)
		return
	}
	ui.hits[ui.n_hits] = hit
	ui.n_hits += 1
}

@(private = "package")
add_field_style :: proc(ui: ^Ui, style: dagda.Field_Style) {
	if ui.n_field_styles >= len(ui.field_styles) {
		full(ui)
		return
	}
	ui.field_styles[ui.n_field_styles] = style
	ui.n_field_styles += 1
}

@(private = "package")
add_scroll_container :: proc(ui: ^Ui, sc: dagda.Scroll_Container, children: []dagda.Object_Id) {
	if ui.n_scroll_containers >= len(ui.scroll_containers) || ui.n_scroll_children + len(children) > len(ui.scroll_children) {
		full(ui)
		return
	}
	start := ui.n_scroll_children
	copy(ui.scroll_children[start:start + len(children)], children)
	ui.n_scroll_children += len(children)
	entry := sc
	entry.child_ids = ui.scroll_children[start:ui.n_scroll_children]
	ui.scroll_containers[ui.n_scroll_containers] = entry
	ui.n_scroll_containers += 1
}

// format copies a formatted string into the Ui's frame text buffer; the
// string stays valid until the build after next. "" when full.
@(private = "package")
keep_text :: proc(ui: ^Ui, s: string) -> string {
	buf := ui.text[ui.text_side]
	if ui.text_used + len(s) > len(buf) {
		full(ui)
		return ""
	}
	copy(buf[ui.text_used:], s)
	out := string(buf[ui.text_used:ui.text_used + len(s)])
	ui.text_used += len(s)
	return out
}

// label adds a read-only text element in a token text style. Its text starts
// at rect.x (no inset), so labels line up with the controls beside them.
Text_Style :: enum u8 {
	Body,
	Muted,
	Small,
	Title,   // a page title: font_title, bold, text_heading
	Danger,
	Heading, // a section heading: font_heading, bold, text_heading
	Caption, // a field caption or secondary line: font_small, text_muted
	Mono,    // an identifier, role or code: font_small in MONO_FAMILY
}

// MONO_FAMILY is the family Mono labels draw in. The controls register it
// from the first of MONO_FONT_PATHS that exists (attach); without one, the
// host looks for an installed family of this name, then uses the UI font.
MONO_FAMILY :: "monospace"

MONO_FONT_PATHS :: [?]string{
	"/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
	"/usr/share/fonts/truetype/noto/NotoSansMono-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
	"/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
	"/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
	"/System/Library/Fonts/SFNSMono.ttf",
	"/System/Library/Fonts/Menlo.ttc",
	"C:/Windows/Fonts/CascadiaMono.ttf",
	"C:/Windows/Fonts/consola.ttf",
}

label :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, text: string, style := Text_Style.Body, align := dagda.Label_H_Align.Left) {
	m := control_begin(ui)
	defer control_end(ui, m)
	t := ui.tokens
	color := t.text
	size := t.font_body
	weight: Maybe(dagda.Font_Weight)
	switch style {
	case .Body:
	case .Muted:   color = t.text_muted
	case .Small:   color, size = t.text_muted, t.font_small
	case .Title:   color, size, weight = t.text_heading, t.font_title, .Semibold
	case .Danger:  color, size = t.danger_subtle_text, t.font_small
	case .Heading: color, size, weight = t.text_heading, t.font_heading, .Semibold
	case .Caption: color, size = t.text_muted, t.font_small
	case .Mono:    size = t.font_small
	}
	if ui.n_label_styles >= len(ui.label_styles) || (style == .Mono && ui.n_text_families >= len(ui.text_families)) {
		full(ui)
		return
	}
	if style == .Mono {
		ui.text_families[ui.n_text_families] = {id = info.id, family = MONO_FAMILY}
		ui.n_text_families += 1
	}
	add_element(ui, info, .Label, rect, text)
	add_label_style(ui, info.id, {box = .None, color = color, font_size = px(t, size), align = align, valign = .Middle, inset = 0, weight = weight})
}

// shape paints app content among the controls: a rectangle (rounded by
// radius), or an ellipse with kind = .Ellipse, in canvas units. Use it for
// artwork, previews and swatches; it is not focusable and takes no input.
// shadow is in canvas units already scaled (scale_shadow scales a token
// shadow); the zero value draws none.
shape :: proc(ui: ^Ui, id: dagda.Object_Id, rect: dagda.Rect, fill: Color, kind := dagda.Element_Kind.Rectangle, radius: f32 = 0, stroke: Color = {}, stroke_width: f32 = 0, role := "", shadow: dagda.Shadow = {}) {
	m := control_begin(ui)
	defer control_end(ui, m)
	add_shape(ui, id, role, kind, rect, fill, stroke, stroke_width, radius, shadow = shadow)
}

// image paints one of the app's images (App.images, by image_id) fitted into
// rect. A set tint recolours it, so a one-colour SVG such as a logo can take a
// token colour. It is not focusable and takes no input.
// name is what assistive technology reads; leave it empty for decoration.
image :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, image_id: u64, tint: Color = {}, name := "") {
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 1, 1) {
		return
	}
	add_element(ui, info, .Image, rect)
	ui.graphics[ui.n_graphics] = {id = info.id, image_id = image_id, image_fit = .Fit, image_tint = tint}
	ui.n_graphics += 1
	if len(name) > 0 {
		add_a11y(ui, {id = info.id, role = .Label, name = name})
	}
}

// text adds read-only app text at an explicit size (canvas units, before
// scale), colour and weight, for content such as a document preview. Text in
// the app's own chrome should use label and a token style instead. family
// names a font family (borrowed, like the text); empty keeps the UI font.
text :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, s: string, size: f32, color: Color, bold := false, align := dagda.Label_H_Align.Left, family := "") {
	m := control_begin(ui)
	defer control_end(ui, m)
	t := ui.tokens
	if ui.n_label_styles >= len(ui.label_styles) || (len(family) > 0 && ui.n_text_families >= len(ui.text_families)) {
		full(ui)
		return
	}
	add_element(ui, info, .Label, rect, s)
	add_label_style(ui, info.id, {box = .None, color = color, font_size = px(t, size), align = align, valign = .Middle, inset = 0, weight = bold ? dagda.Font_Weight.Bold : nil})
	if len(family) > 0 {
		ui.text_families[ui.n_text_families] = {id = info.id, family = family}
		ui.n_text_families += 1
	}
}
