package dagda

// Toggle_State is the app-owned persistent state of a toggle button:
//   .Off   — the formatting or feature is absent across the selection
//   .On    — the formatting or feature is present across the whole selection
//   .Mixed — the selection contains both formatted and unformatted content
//
// Ordinary buttons have no toggle entry in the resolved frame (toggle_state_of
// returns ok=false) and keep their existing appearance, inspect output, and
// semantics.
Toggle_State :: enum u8 {
	Off,
	On,
	Mixed,
}

// Toggle_Button binds an optional persistent toggle state to a stable Button
// element ID in a borrowed table (sdlhost.App.toggle_buttons) so element
// definitions keep their existing shape. Setting state = nil leaves a slot
// unbound so fixed-size backing arrays can clear entries in place without
// reslicing (Object_Id 0 is valid).
Toggle_Button :: struct {
	id:    Object_Id,
	state: Maybe(Toggle_State),
}

// toggle_state_valid reports whether s is one of the three defined toggle states.
toggle_state_valid :: proc(s: Toggle_State) -> bool {
	return s == .Off || s == .On || s == .Mixed
}

// toggle_state_of returns the resolved persistent toggle state for id in
// frame, or (.Off, false) for an ordinary button or non-button element.
// The host resolves App.toggle_buttons once per rebuild, keeping only .Button
// elements present in that frame with an explicit valid state; the first valid
// entry wins for an ID listed twice. Painting, driver inspect, and semantic or
// accessibility adapters all read this table.
toggle_state_of :: proc(frame: Frame, id: Object_Id) -> (state: Toggle_State, ok: bool) {
	for entry in frame.toggle_buttons {
		if entry.id == id {
			if v, has := entry.state.?; has && toggle_state_valid(v) {
				return v, true
			}
		}
	}
	return .Off, false
}
