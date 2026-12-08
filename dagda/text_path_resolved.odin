package dagda

// Resolved curved-text metadata published on Frame.text_paths (#277 part 2).
// Kept separate from path_text.odin (part 1) so core geometry and host/driver
// resolution stay cleanly decoupled.

Text_Path_Kind :: enum {
	Arc,
	Cubic,
	Polyline,
}

Resolved_Text_Path :: struct {
	id:            Object_Id,
	kind:          Text_Path_Kind,
	path_length:   f32,
	placed_width:  f32,
	scale:         f32,
	clipped:       bool,
	extent_canvas: Rect, // measured union of rotated glyph ink extents (canvas units)
	extent_window: Rect, // extent_canvas transformed to logical window coordinates
}

text_path_kind_of :: proc(path: Text_Path) -> Text_Path_Kind {
	switch _ in path {
	case Path_Arc:      return .Arc
	case Path_Cubic:    return .Cubic
	case Path_Polyline: return .Polyline
	}
	return .Arc
}

text_path_of :: proc(frame: Frame, id: Object_Id) -> (Resolved_Text_Path, bool) {
	for tp in frame.text_paths {
		if tp.id == id {
			return tp, true
		}
	}
	return {}, false
}
