package dagda

// text_selectable reports whether id is opted into read-only label text
// selection in frame (sdlhost App.selectable_text_targets, #341). The host
// resolves the table once per rebuild, keeping only read-only Label elements
// present in the frame (excluding editable fields and curved text paths).
text_selectable :: proc(frame: Frame, id: Object_Id) -> bool {
	for target in frame.selectable_text_targets {
		if target == id {
			return true
		}
	}
	return false
}
