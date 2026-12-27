package controls

import "dagda:dagda"

// Scroll_Area is a region of the page that scrolls vertically when its
// content is taller than the viewport. Build the content between scroll_begin
// and scroll_end in canvas units, laid out from the viewport's top-left as if
// the viewport were as tall as the content. The host clips the content to the
// viewport, scrolls it by wheel, keys and scroll bar drag, and scrolls the
// focused control into view; drivers see the area as a scroll container with
// the area's ID and role.
//
// The clip is the viewport, and a focus ring is drawn 3 pt outside its
// control. Leave 4 pt between the viewport's edges and focusable content
// (start the viewport above and left of the content, and pass pad = 4 to
// scroll_end), as the controls gallery does, or rings at the edge are cut.
Scroll_Area :: struct {
	info:     dagda.Object_Info,
	viewport: dagda.Rect,
	first:    int, // the first element built inside
}

// scroll_begin starts a scrolling region over viewport.
scroll_begin :: proc(ui: ^Ui, info: dagda.Object_Info, viewport: dagda.Rect) -> Scroll_Area {
	return {info = info, viewport = viewport, first = ui.n_elements}
}

// scroll_end makes everything built since scroll_begin the area's content.
// content_height is how tall the content is; 0 measures it from what was
// built, to the bottom of the lowest element plus pad. content_width is how
// wide it is; 0 is the viewport's width. Content wider than the viewport
// scrolls sideways too, by shift-wheel, trackpad and keys.
scroll_end :: proc(ui: ^Ui, a: ^Scroll_Area, content_height: f32 = 0, pad: f32 = 0, content_width: f32 = 0) {
	last := ui.n_elements
	if a.first > last {
		return
	}
	n := last - a.first
	if ui.n_scroll_containers >= len(ui.scroll_containers) || ui.n_scroll_children + n > len(ui.scroll_children) {
		full(ui)
		return
	}
	start := ui.n_scroll_children
	bottom := a.viewport.y
	for &e, i in ui.elements[a.first:last] {
		bottom = max(bottom, e.bounds.y + e.bounds.height)
		// Children are placed in content coordinates: from the viewport's
		// top-left corner, before the host's scroll offset.
		e.bounds.x -= a.viewport.x
		e.bounds.y -= a.viewport.y
		ui.scroll_children[start + i] = e.info.id
	}
	ui.n_scroll_children += n
	h := content_height > 0 ? content_height : bottom - a.viewport.y + px(ui.tokens, pad)
	ui.scroll_containers[ui.n_scroll_containers] = {
		id           = a.info.id,
		role         = a.info.role,
		viewport     = a.viewport,
		content_size = {max(content_width, a.viewport.width), max(h, a.viewport.height)},
		child_ids    = ui.scroll_children[start:ui.n_scroll_children],
	}
	ui.n_scroll_containers += 1
}
