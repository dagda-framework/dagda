package sdlhost

import "dagda:dagda"

// Frame_Tables holds dynamic per-frame borrowed table slices that a builder
// (such as mdview.View) can publish to the active host at the end of App.canvas
// / App.view via set_frame_tables. This lets dynamic views grow backing arrays
// from content size without silent truncation or stale slice headers (#408).
Frame_Tables :: struct {
	graphics:                []Graphic,
	label_styles:            []dagda.Label_Style_Entry,
	styled_texts:            []dagda.Styled_Text_Entry,
	text_links:              []dagda.Text_Link,
	inline_images:           []dagda.Inline_Image,
	selectable_text_targets: []dagda.Object_Id,
	wrap_text_targets:       []dagda.Object_Id,
	text_families:           []Text_Family_Entry,
	accessibility_nodes:     []Accessibility_Node,
	scroll_containers:       []dagda.Scroll_Container,
}

// set_frame_tables updates the active host's borrowed per-frame table slices
// during a canvas or view builder. Permitted only on the host thread while
// building a frame; ignored outside a builder.
set_frame_tables :: proc(tables: Frame_Tables) {
	if dispatch_host == nil || !dispatch_in_builder {
		return
	}
	h := dispatch_host
	h.app.graphics = tables.graphics
	h.app.label_styles = tables.label_styles
	h.app.styled_texts = tables.styled_texts
	h.app.text_links = tables.text_links
	h.app.inline_images = tables.inline_images
	h.app.selectable_text_targets = tables.selectable_text_targets
	h.app.wrap_text_targets = tables.wrap_text_targets
	h.app.text_families = tables.text_families
	h.app.accessibility_nodes = tables.accessibility_nodes
	h.app.scroll_containers = tables.scroll_containers
}
