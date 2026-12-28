package dagda

import "core:mem"

// A reusable element: the smallest unit an app can show, hit-test,
// and act on. Elements reuse Object_Id / Object_Info for their
// stable identity and semantic role.

Element_Kind :: enum {
	Label,
	Button,
	Frame,  // stroked selection rectangle
	Handle, // filled square centered in its bounds
	Rectangle,
	Ellipse,
	Line,
	Image,
	Path,
	Custom,
}

// Frame and Handle are visual overlays. They are inspectable by ID and role,
// and pointer hit-testing passes through them to the element they decorate.
is_decoration :: proc(kind: Element_Kind) -> bool {
	return kind == .Frame || kind == .Handle
}

// Actions an element can offer. Only Activate exists in this slice.
Action :: enum {
	Activate,
}

Action_Set :: bit_set[Action]

// An app-supplied element definition. The view borrows the text
// and role strings; the app keeps them alive while the view and
// any frame resolved from it are in use.
Element :: struct {
	info: Object_Info, // stable id + semantic role
	kind: Element_Kind,
	text: string,
	// disabled marks a .Button that is shown but cannot be used (#243): it
	// offers no actions, so a click, Space/Enter, a driver invoke or an
	// assistive press does nothing, Tab skips it, and a host paints it with
	// the disabled colours (Button_Style.disabled_*,
	// Palette.button_disabled_*). Its kind and ID stay the same, so an app
	// flips this field instead of swapping the element for a label. Ignored
	// on every other kind.
	disabled: bool,
}

// A view is a borrowed slice of element definitions owned by the app.
View :: struct {
	elements: []Element,
}

Size :: struct {
	width:  f32,
	height: f32,
}

Point :: struct {
	x: f32,
	y: f32,
}

// Bounds in logical window coordinates: x/y is the top-left
// corner, and the covered range is [x, x+width) x [y, y+height).
Rect :: struct {
	x:      f32,
	y:      f32,
	width:  f32,
	height: f32,
}

contains :: proc(r: Rect, p: Point) -> bool {
	return p.x >= r.x && p.x < r.x + r.width && p.y >= r.y && p.y < r.y + r.height
}

// One element after layout: everything an inspector, hit-tester,
// or agent needs without touching the app's definitions again.
// bounds is in logical window coordinates. canvas_bounds is the
// element's original rectangle in canvas coordinates when the
// frame was resolved from a Canvas (see canvas.odin); for a flow
// layout it equals bounds.
Resolved_Element :: struct {
	info:           Object_Info,
	kind:           Element_Kind,
	text:           string, // borrowed from the view definition
	bounds:         Rect,
	canvas_bounds:  Rect,
	actions:        Action_Set,
	disabled:       bool, // a .Button defined disabled; actions is then empty
	window_overlay:      bool, // host chrome (menu bar / popup) painted in window coordinates over any canvas clip
	zoomed:              bool, // true when resolved through Frame.zoom_transform (non-chrome element with Canvas.zoom active)
	has_clip:            bool, // true when clipped to a scroll container viewport
	clip_window:         Rect, // scroll container clip rectangle in logical window coordinates
	scroll_container_id: Object_Id, // owning scroll container ID when has_clip is true
	focus: Canvas_Focus,
	focus_owner: Object_Id, // Tab traversal for a Composite_Part resumes from this composite
}

// A resolved frame. Element IDs are unique within a frame and
// stable across rebuilds of the same view; roles may repeat.
// The frame owns its resolved-element storage
// (release it with frame_destroy); the text and role strings it
// points at stay owned by the app's view definitions, so a frame
// must not outlive them or a rebuild of the view.
Frame :: struct {
	elements:         []Resolved_Element,
	allocator:        mem.Allocator,
	transform:        Canvas_Transform, // valid when has_canvas is set
	has_canvas:       bool,
	has_zoom:         bool,             // valid when Canvas.zoom was active
	zoom_transform:   Canvas_Transform, // effective transform for zoomed elements
	zoom_clip_window: Rect,             // zoom region clipped to fitted canvas, in window coords
	zoom_clip_canvas: Rect,             // zoom region clipped to canvas bounds, in canvas coords
	// Resolved read-only label styles (see label_style_of). Borrowed, not
	// owned: resolve and resolve_canvas leave it empty, a host fills it with
	// storage it keeps alive as long as the frame, and frame_destroy does not
	// free it.
	label_styles: []Label_Style_Entry,
	// Resolved toggle button states (see toggle_state_of). Borrowed, not owned:
	// resolve and resolve_canvas leave it empty, a host fills it with storage
	// it keeps alive as long as the frame, and frame_destroy does not free it.
	toggle_buttons: []Toggle_Button,
	// Resolved styled text runs and paragraph alignments (see styled_text_of).
	// Borrowed, not owned: resolve and resolve_canvas leave it empty, a host
	// fills it with storage it keeps alive as long as the frame, and
	// frame_destroy does not free it.
	styled_texts: []Styled_Text_Entry,
	// Resolved tooltips (see tooltip_of). Borrowed, not owned: resolve and
	// resolve_canvas leave it empty, a host fills it with storage it keeps
	// alive as long as the frame, and frame_destroy does not free it.
	tooltips: []Tooltip_Entry,
	// Focus scopes and explicit tab order (see focus_scope.odin). Borrowed,
	// not owned: resolve and resolve_canvas leave them empty, a host fills
	// them with a validated table it keeps alive as long as the frame, and
	// frame_destroy does not free them. focus_scope_error is set (and
	// focus_scopes left empty) when the declared table was rejected.
	focus_scopes:      []Focus_Scope,
	tab_order:         []Tab_Index,
	focus_scope_error: Focus_Scope_Error,
	// Resolved dropdowns (see dropdown_of). Borrowed, not owned: resolve and
	// resolve_canvas leave it empty, a host fills it with storage it keeps
	// alive as long as the frame, and frame_destroy does not free it.
	dropdowns: []Dropdown_Entry,
	// Resolved colour pickers (see color_picker_of). Borrowed, not owned:
	// resolve and resolve_canvas leave it empty, a host fills it with storage
	// it keeps alive as long as the frame, and frame_destroy does not free it.
	color_pickers: []Color_Picker_Entry,
	// Resolved checked states of menu items (see menu_check_of). Borrowed, not
	// owned: resolve and resolve_canvas leave it empty, a host fills it with
	// storage it keeps alive as long as the frame, and frame_destroy does not
	// free it.
	menu_checks: []Menu_Check,
	// Resolved submenu structure of menu items (see menu_tree_of). Borrowed,
	// not owned, like menu_checks.
	menu_tree: []Menu_Tree_Entry,
	// Resolved menu mnemonic access keys (see menu_access_key_of, #245).
	// Borrowed, not owned, like menu_checks.
	menu_access_keys: []Menu_Access_Entry,
	// Resolved per-paragraph indents (see paragraph_indent_of). Borrowed,
	// not owned, like styled_texts.
	paragraph_indents: []Paragraph_Indent,
	// Resolved per-paragraph tab stops (see paragraph_tabs_of). Borrowed,
	// not owned, like paragraph_indents.
	paragraph_tabs: []Paragraph_Tabs,
	// Resolved per-element clockwise rotations in degrees (see rotation_of).
	// Borrowed, not owned: resolve and resolve_canvas leave it empty, a host
	// fills it with storage it keeps alive as long as the frame, and
	// frame_destroy does not free it.
	rotations: []Element_Rotation,
	// Resolved per-element gradient fills (see gradient_of, #264).
	// Borrowed, not owned: resolve and resolve_canvas leave it empty, a host
	// fills it with storage it keeps alive as long as the frame, and
	// frame_destroy does not free it.
	gradients: []Element_Gradient,
	// Resolved curved-text elements (see text_path_of, #277). Borrowed, not
	// owned: resolve and resolve_canvas leave it empty, a host fills it with
	// storage it keeps alive as long as the frame, and frame_destroy does not
	// free it.
	text_paths: []Resolved_Text_Path,
	// IDs of styled text elements that soft-wrap (see text_wraps). Borrowed,
	// not owned: resolve and resolve_canvas leave it empty, a host fills it
	// with storage it keeps alive as long as the frame, and frame_destroy does
	// not free it.
	wrap_text_targets: []Object_Id,
	// Default font families of Label elements (see text_family_of, #219).
	// Borrowed, not owned: resolve and resolve_canvas leave it empty, a host
	// fills it with storage it keeps alive as long as the frame, and
	// frame_destroy does not free it.
	text_families: []Text_Family_Entry,
	// Resolved scroll containers (see scroll_container_of). Borrowed, not owned:
	// resolve and resolve_canvas leave it empty, a host fills it with storage
	// it keeps alive as long as the frame, and frame_destroy does not free it.
	scroll_containers: []Resolved_Scroll_Container,
	// Resolved per-button styles (see button_style_of). Borrowed, not owned,
	// like label_styles.
	button_styles: []Button_Style_Entry,
	// Misspelled words of spell-checked fields (see spelling_of, #158).
	// Borrowed, not owned, like label_styles.
	spelling: []Spelling_Entry,
	// Opt-in per-ID declaration sites (see source_location_of in source.odin).
	// Borrowed, not owned, and present only in DAGDA_SOURCE_LOCATIONS builds:
	// release Frames carry it as a zero-sized type (no storage, no lookup).
	source_locations: Source_Locations_Table,
	// Resolved drop shadows (see shadow_of, #310). Borrowed, not owned:
	// resolve and resolve_canvas leave it empty, a host fills it with storage
	// it keeps alive as long as the frame, and frame_destroy does not free it.
	shadows: []Element_Shadow,
	// Active surface state (#312). Borrowed, not owned: the host fills it
	// and frame_destroy does not free it. Empty when no element sets a
	// surface or a pressed offset.
	surface_reports: []Surface_Report,
	// The shown popover, if any (see popover_of, #346). Borrowed, not owned:
	// resolve and resolve_canvas leave it empty, a host fills it with storage
	// it keeps alive as long as the frame, and frame_destroy does not free it.
	popovers: []Popover_Entry,
	// IDs of read-only Label elements opted into text selection and copy
	// (see text_selectable, #341). Borrowed, not owned: resolve and
	// resolve_canvas leave it empty, a host fills it with storage it keeps
	// alive as long as the frame, and frame_destroy does not free it.
	selectable_text_targets: []Object_Id,
	// Resolved masked password fields (#347). Borrowed, not owned: the host
	// fills it and frame_destroy does not free it. Empty when no field is masked.
	masked_fields: []Masked_Field,
	// Resolved per-field styles for editable fields (see field_style_of, #355).
	// Borrowed, not owned: resolve and resolve_canvas leave it empty, a host
	// fills it with storage it keeps alive as long as the frame, and
	// frame_destroy does not free it.
	field_styles: []Field_Style,
	// Resolved inline links and entities on Label elements (#342, see
	// inline_text.odin). Borrowed, not owned: resolve and resolve_canvas leave
	// it empty, a host fills it with storage it keeps alive as long as the
	// frame, and frame_destroy does not free it.
	text_links: []Resolved_Text_Link,
	// Resolved inline image runs on Label elements (#342, see inline_text.odin).
	// Borrowed, not owned, like text_links.
	inline_images: []Resolved_Inline_Image,
	// Resolved painted extents of level and upright .Line elements (see
	// line_extent_of, #335). Borrowed, not owned: resolve and resolve_canvas
	// leave it empty, a host fills it with storage it keeps alive as long as
	// the frame, and frame_destroy does not free it.
	line_extents: []Line_Extent,
	data_tables: []Data_Table_Info,
	// Resolved per-paragraph line and paragraph spacing (see
	// paragraph_spacing_of, #323). Borrowed, not owned, like
	// paragraph_indents.
	paragraph_spacings: []Paragraph_Spacing,
}

// element_disabled reports whether an element definition resolves disabled:
// only a .Button or a .Custom drawing can be.
element_disabled :: proc(kind: Element_Kind, disabled: bool) -> bool {
	return disabled && (kind == .Button || kind == .Custom)
}

// element_actions is the action set a resolved element offers: the kind's
// actions (actions_for), or none when it is disabled.
element_actions :: proc(kind: Element_Kind, disabled: bool) -> Action_Set {
	if element_disabled(kind, disabled) {
		return {}
	}
	return actions_for(kind)
}

actions_for :: proc(kind: Element_Kind) -> Action_Set {
	switch kind {
	case .Label, .Frame, .Handle, .Rectangle, .Ellipse, .Line, .Image, .Path:
		return {}
	case .Button, .Custom:
		return {.Activate}
	}
	return {}
}

// Small frames stay on an allocation-free pairwise scan so normal decks pay
// no hash-table allocation or setup cost; larger frames switch to a single
// open-addressed table allocated from the caller's allocator.
@(private = "package")
UNIQUE_ID_LINEAR_THRESHOLD :: 32

@(private = "package")
resolved_ids_unique :: proc(elements: []Resolved_Element, allocator: mem.Allocator) -> bool {
	n := len(elements)
	if n <= 1 {
		return true
	}
	if n <= UNIQUE_ID_LINEAR_THRESHOLD {
		for element, i in elements {
			id := element.info.id
			for prev in elements[:i] {
				if prev.info.id == id {
					return false
				}
			}
		}
		return true
	}
	if n > max(int) / 4 {
		return false
	}
	cap := 64
	for cap < n * 2 {
		cap <<= 1
	}
	slots, err := make([]Object_Id, cap, allocator)
	if err != nil || len(slots) != cap {
		if len(slots) > 0 {
			delete(slots, allocator)
		}
		return false
	}
	defer delete(slots, allocator)

	mask := u64(cap - 1)
	seen_zero := false
	for element in elements {
		id := element.info.id
		if id == 0 {
			if seen_zero {
				return false
			}
			seen_zero = true
			continue
		}
		h := u64(id) * 0x9e3779b97f4a7c15
		h ~= h >> 32
		idx := int(h & mask)
		for {
			cur := slots[idx]
			if cur == 0 {
				slots[idx] = id
				break
			}
			if cur == id {
				return false
			}
			idx = int((u64(idx) + 1) & mask)
		}
	}
	return true
}

// resolve lays the view out for a viewport. This first slice
// stacks elements vertically with a fixed margin and row height:
// enough to place a label above a button, nothing more.
//
// Element IDs must be unique within a view (roles may repeat):
// an ID names one element in the frame and is meant to stay
// stable for that element across rebuilds, so a duplicate is
// rejected here rather than resolved ambiguously downstream.
resolve :: proc(view: View, viewport: Size, allocator := context.allocator) -> (Frame, bool) {
	elements, err := make([]Resolved_Element, len(view.elements), allocator)
	if err != nil || len(elements) != len(view.elements) {
		if len(elements) > 0 {
			delete(elements, allocator)
		}
		return {}, false
	}
	margin: f32 = 16
	row_height: f32 = 40
	gap: f32 = 8
	width := viewport.width - 2 * margin
	if width < 0 {
		width = 0
	}
	for element, i in view.elements {
		bounds := Rect{x = margin, y = margin + f32(i) * (row_height + gap), width = width, height = row_height}
		elements[i] = {
			info = element.info,
			kind = element.kind,
			text = element.text,
			bounds = bounds,
			canvas_bounds = bounds,
			actions = element_actions(element.kind, element.disabled),
			disabled = element_disabled(element.kind, element.disabled),
		}
	}
	if !resolved_ids_unique(elements, allocator) {
		delete(elements, allocator)
		return {}, false
	}
	return {elements = elements, allocator = allocator}, true
}

frame_destroy :: proc(frame: ^Frame) {
	delete(frame.elements, frame.allocator)
	frame^ = {}
}

// A forward-only walk over the resolved elements whose role
// matches exactly, in declaration order. Create one with
// query_by_role and pull matches with next_match: break out of
// the loop to stop at the first match, or keep calling until it
// reports false to visit every match. Traversal is a single
// forward pass and allocates nothing.
//
// The returned Resolved_Element is a copy of the frame's record,
// but its text and role strings are borrowed from the view the
// frame was resolved from: use them while that frame is alive.
// After a frame rebuild, discard the old query and start a new
// one against the new frame. The filter string passed to
// query_by_role is borrowed, not copied, and must stay valid
// through the whole traversal.
Role_Query :: struct {
	frame: Frame,
	role:  string,
	index: int,
}

query_by_role :: proc(frame: Frame, role: string) -> Role_Query {
	return {frame = frame, role = role}
}

next_match :: proc(query: ^Role_Query) -> (Resolved_Element, bool) {
	for query.index < len(query.frame.elements) {
		element := query.frame.elements[query.index]
		query.index += 1
		if element.info.role == query.role {
			return element, true
		}
	}
	return {}, false
}

// find returns the resolved element with the given stable ID.
find :: proc(frame: Frame, id: Object_Id) -> (Resolved_Element, bool) {
	for element in frame.elements {
		if element.info.id == id {
			return element, true
		}
	}
	return {}, false
}

// element_hits reports whether window point p falls inside non-overlay element
// el in frame, applying zoom clip, scroll clip, text-path extents, line
// extents, and element rotation.
element_hits :: proc(frame: Frame, el: Resolved_Element, p: Point) -> bool {
	if el.zoomed && frame.has_zoom && !contains(frame.zoom_clip_window, p) {
		return false
	}
	if el.has_clip && !contains(el.clip_window, p) {
		return false
	}
	// No text paths, rotations or line extents in the frame: the element's
	// own bounds are its hit area, without the per-element lookups below.
	if len(frame.text_paths) == 0 && len(frame.rotations) == 0 && len(frame.line_extents) == 0 {
		return contains(el.bounds, p)
	}
	if tp, has_tp := text_path_of(frame, el.info.id); has_tp && tp.extent_window.width > 0 && tp.extent_window.height > 0 {
		return contains(tp.extent_window, p)
	}
	return contains_rotated(line_extent_bounds(frame, el), p, rotation_of(frame, el.info.id))
}

// hit_test is the one hit-testing path for every frame. Visible window overlays
// (such as host menu bars and open popups) are tested in reverse draw order
// first, before canvas clipping is applied to underlying elements. For a canvas
// frame the window point is then clipped to the fitted canvas rectangle in
// window coordinates (so a letterbox click, or one beyond the canvas edge on an
// element that extends past it, misses), and underlying resolved window
// rectangles are tested in reverse draw order so the last-drawn element wins.
// Edges are inclusive on the left/top and exclusive on the right/bottom.
hit_test :: proc(frame: Frame, p: Point) -> (Object_Id, bool) {
	for i := len(frame.elements) - 1; i >= 0; i -= 1 {
		el := &frame.elements[i]
		if el.window_overlay && contains(el.bounds, p) {
			return el.info.id, true
		}
	}
	if frame.has_canvas {
		fitted := Rect{
			x = frame.transform.offset.x,
			y = frame.transform.offset.y,
			width = frame.transform.canvas.width * frame.transform.scale,
			height = frame.transform.canvas.height * frame.transform.scale,
		}
		if !contains(fitted, p) {
			return 0, false
		}
	}
	for i := len(frame.elements) - 1; i >= 0; i -= 1 {
		el := &frame.elements[i]
		if !el.window_overlay && !is_decoration(el.kind) && element_hits(frame, el^, p) {
			return el.info.id, true
		}
	}
	return 0, false
}

// The app's action handler. Pointer clicks and agent invocations
// reach this same procedure. Return true when the action applied.
Action_Handler :: #type proc(user_data: rawptr, id: Object_Id, action: Action) -> bool

Invoke_Result :: enum {
	Applied,
	Unknown_Object,
	Unsupported_Action,
	Not_Handled,
}

// invoke dispatches an action by stable element ID: this is the
// agent path. It changes nothing when the ID is unknown or the
// element does not offer the action.
invoke :: proc(frame: Frame, id: Object_Id, action: Action, handler: Action_Handler, user_data: rawptr = nil) -> Invoke_Result {
	element, found := find(frame, id)
	if !found {
		if link, is_link := text_link_find_action(frame, id); is_link {
			if parent, has_parent := find(frame, link.id); !has_parent || parent.disabled {
				return .Unsupported_Action
			}
			if action != .Activate {
				return .Unsupported_Action
			}
			if handler == nil || !handler(user_data, id, action) {
				return .Not_Handled
			}
			return .Applied
		}
		return .Unknown_Object
	}
	if action not_in element.actions {
		return .Unsupported_Action
	}
	if handler == nil || !handler(user_data, id, action) {
		return .Not_Handled
	}
	return .Applied
}

// click dispatches a pointer press at p: this is the pointer
// path, and it resolves through the very same handler as invoke.
click :: proc(frame: Frame, p: Point, handler: Action_Handler, user_data: rawptr = nil) -> Invoke_Result {
	id, found := hit_test(frame, p)
	if !found {
		return .Unknown_Object
	}
	return invoke(frame, id, .Activate, handler, user_data)
}
