package controls

import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Split view (#437): horizontal (left/right) or vertical (top/bottom)
// draggable divider with min/max pane sizes that preserves the primary pane's
// size across rebuilds and window resizes, supports keyboard arrow resizing
// when focused, paints hover/active visual affordances strictly from skin
// tokens, and exposes the Splitter accessibility role.

Split_Axis :: enum u8 {
	Horizontal, // side-by-side panes separated by a vertical divider
	Vertical,   // stacked panes separated by a horizontal divider
}

Split_View_State :: struct {
	size:       f32,        // primary pane size in canvas units (preserved across rebuilds/resizes)
	min_first:  f32,        // minimum first pane size (canvas units)
	max_first:  f32,        // maximum first pane size (0 = limited only by total - min_second)
	min_second: f32,        // minimum second pane size (canvas units)
	step:       f32,        // keyboard resize step (default 16 canvas units)
	axis:       Split_Axis,

	// Live interaction state.
	divider_id: dagda.Object_Id,
	rect:       dagda.Rect,
	divider_w:  f32,
	hovered:    bool,
	dragging:   bool,
	drag_start: f32,
	drag_size:  f32,
}

split_view_init :: proc(
	sv: ^Split_View_State,
	initial_size: f32,
	min_first: f32 = 140,
	max_first: f32 = 0,
	min_second: f32 = 140,
	axis := Split_Axis.Horizontal,
	step: f32 = 16,
) {
	sv^ = {
		size       = initial_size,
		min_first  = max(min_first, 0),
		max_first  = max(max_first, 0),
		min_second = max(min_second, 0),
		step       = step > 0 ? step : 16,
		axis       = axis,
	}
}

// split_view_bounds computes the effective [lo, hi] primary pane size bounds
// for a container span and divider thickness.
split_view_bounds :: proc(sv: ^Split_View_State, total, divider_w: f32) -> (lo, hi: f32) {
	avail := max(total - divider_w, 0)
	lo = min(sv.min_first, avail)
	hi = max(avail - sv.min_second, 0)
	if sv.max_first > 0 {
		hi = min(hi, sv.max_first)
	}
	if hi < lo {
		// Container is tighter than min_first + min_second: split proportionally
		// without producing negative panes.
		lo = avail * 0.5
		hi = lo
	}
	return lo, hi
}

// split_view divides rect along sv.axis, paints the skin-driven draggable
// divider with hairline + centered grip handle, and returns the first and
// second pane rectangles.
split_view :: proc(ui: ^Ui, sv: ^Split_View_State, info: dagda.Object_Info, rect: dagda.Rect) -> (first, second: dagda.Rect) {
	t := ui.tokens
	g := px(t, 8)
	total := sv.axis == .Vertical ? rect.height : rect.width
	lo, hi := split_view_bounds(sv, total, g)
	sz := clamp(sv.size, lo, hi)

	sv.divider_id = info.id
	sv.rect = rect
	sv.divider_w = g

	d: dagda.Rect
	if sv.axis == .Vertical {
		first = {rect.x, rect.y, rect.width, sz}
		d = {rect.x, rect.y + sz, rect.width, g}
		second = {rect.x, rect.y + sz + g, rect.width, max(rect.height - sz - g, 0)}
	} else {
		first = {rect.x, rect.y, sz, rect.height}
		d = {rect.x + sz, rect.y, g, rect.height}
		second = {rect.x + sz + g, rect.y, max(rect.width - sz - g, 0), rect.height}
	}

	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 3, 2) {
		return first, second
	}

	active := sv.dragging || sv.hovered
	line_col := active ? t.accent : t.border
	grip_col := active ? t.accent : t.border_strong
	line_w := active ? max(px(t, 2), 2) : max(px(t, 1), 1)

	// Centered hairline rule along the full divider length.
	line_rect: dagda.Rect
	grip_rect: dagda.Rect
	grip_len := px(t, 36)
	grip_thick := px(t, 3)
	if sv.axis == .Vertical {
		line_rect = {d.x, d.y + (g - line_w) / 2, d.width, line_w}
		gl := min(grip_len, max(d.width - px(t, 16), 0))
		grip_rect = {d.x + (d.width - gl) / 2, d.y + (g - grip_thick) / 2, gl, grip_thick}
	} else {
		line_rect = {d.x + (g - line_w) / 2, d.y, line_w, d.height}
		gl := min(grip_len, max(d.height - px(t, 16), 0))
		grip_rect = {d.x + (g - grip_thick) / 2, d.y + (d.height - gl) / 2, grip_thick, gl}
	}

	add_shape(ui, part_id(info.id, 1), "", .Rectangle, line_rect, line_col)
	if grip_rect.width > 0 && grip_rect.height > 0 {
		add_shape(ui, part_id(info.id, 2), "", .Rectangle, grip_rect, grip_col, radius = grip_thick / 2)
	}

	// Focusable transparent hit target over the full divider strip.
	add_element(ui, info, .Button, d, "")
	st := button_style(t, .Quiet)
	st.corner_radius = 0
	st.hover = active ? Color{t.accent.r, t.accent.g, t.accent.b, 28} : Color{}
	st.pressed = Color{t.accent.r, t.accent.g, t.accent.b, 48}
	add_button_style(ui, info.id, st)
	add_a11y(ui, {
		id   = info.id,
		role = .Splitter,
		name = "Split view divider",
	})
	scope_add(ui, {}, info.id)
	return first, second
}

// split_view_pointer translates App.on_pointer press/drag/release gestures on
// the split divider, clamping the updated primary pane size to [min_first,
// max_first] while respecting min_second.
split_view_pointer :: proc(sv: ^Split_View_State, ev: sdlhost.Pointer_Event) -> bool {
	pos := sv.axis == .Vertical ? ev.point.y : ev.point.x
	switch ev.phase {
	case .Press:
		if !ev.has_target || ev.target_id != sv.divider_id {
			sv.dragging = false
			return false
		}
		total := sv.axis == .Vertical ? sv.rect.height : sv.rect.width
		lo, hi := split_view_bounds(sv, total, sv.divider_w)
		sv.dragging = true
		sv.drag_start = pos
		sv.drag_size = clamp(sv.size, lo, hi)
		return true
	case .Move:
		if !sv.dragging {
			return false
		}
		total := sv.axis == .Vertical ? sv.rect.height : sv.rect.width
		lo, hi := split_view_bounds(sv, total, sv.divider_w)
		if hi <= lo {
			return false
		}
		next := clamp(sv.drag_size + (pos - sv.drag_start), lo, hi)
		if next == sv.size {
			return false
		}
		sv.size = next
		return true
	case .Release, .Cancel:
		if !sv.dragging {
			return false
		}
		if ev.phase == .Release {
			total := sv.axis == .Vertical ? sv.rect.height : sv.rect.width
			lo, hi := split_view_bounds(sv, total, sv.divider_w)
			if hi > lo {
				sv.size = clamp(sv.drag_size + (pos - sv.drag_start), lo, hi)
			}
		}
		sv.dragging = false
		return true
	}
	return false
}

// split_view_hover tracks hover over the divider for visual highlight.
split_view_hover :: proc(sv: ^Split_View_State, change: sdlhost.Hover_Change) -> bool {
	hovered := sdlhost.hover_change_contains(change, sv.divider_id)
	if hovered == sv.hovered {
		return false
	}
	sv.hovered = hovered
	return true
}

// split_view_key resizes the split pane when the divider has keyboard focus:
// Left/Right for horizontal splits, Up/Down for vertical splits (Shift steps
// 4x faster), Home/End jump to min/max.
split_view_key :: proc(sv: ^Split_View_State, k: sdlhost.Key, mods: sdlhost.Key_Mods, focused: sdlhost.Focused_Button) -> bool {
	if !focused.focused || focused.id != sv.divider_id {
		return false
	}
	total := sv.axis == .Vertical ? sv.rect.height : sv.rect.width
	lo, hi := split_view_bounds(sv, total, sv.divider_w)
	if hi <= lo {
		// Container has no room to move the divider; preserve remembered size.
		return false
	}
	step := sv.step > 0 ? sv.step : 16
	if .Shift in mods {
		step *= 4
	}
	cur := clamp(sv.size, lo, hi)
	next := cur
	#partial switch k {
	case .Left:
		if sv.axis != .Horizontal { return false }
		next = cur - step
	case .Right:
		if sv.axis != .Horizontal { return false }
		next = cur + step
	case .Up:
		if sv.axis != .Vertical { return false }
		next = cur - step
	case .Down:
		if sv.axis != .Vertical { return false }
		next = cur + step
	case .Home:
		next = lo
	case .End:
		next = hi
	case:
		return false
	}
	next = clamp(next, lo, hi)
	if next == cur || next == sv.size {
		return false
	}
	sv.size = next
	return true
}

// split_view_cursor returns the resize cursor when the pointer hovers or drags
// the divider, or .Auto otherwise.
split_view_cursor :: proc(sv: ^Split_View_State, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	if sv.dragging || (ev.has_target && ev.target_id == sv.divider_id) {
		return sv.axis == .Vertical ? .Resize_NS : .Resize_EW
	}
	return .Auto
}
