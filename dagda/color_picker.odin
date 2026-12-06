package dagda

// Color_Picker_Kind selects what a colour picker offers. The zero value leaves
// a table slot unbound, so fixed-size backing arrays can clear entries in
// place (Object_Id 0 is a valid ID).
//   .Palette — the app's swatches only.
//   .Full    — the swatches plus a "More colours" view with RGB, hex and
//              (when alpha is set) alpha entry.
Color_Picker_Kind :: enum u8 {
	None,
	Palette,
	Full,
}

// Color_Swatch is one colour the app offers, typically theme colours then
// standard colours. Its ID is app-owned and must be unique in the frame (not
// shared with an element, a menu item, a dropdown option, or another swatch);
// swatches that break this are dropped when the host resolves the table.
// name is the swatch's accessible name ("Accent 1", "Dark red").
Color_Swatch :: struct {
	info:  Object_Info,
	color: Color,
	name:  string,
}

// Color_Picker binds a colour picker to an existing .Button (the control that
// opens it, typically a fill or text colour button) in a borrowed table
// (sdlhost.App.color_pickers), so element definitions keep their shape.
//   value    — the current colour, or nil when there is none or the
//              selection mixes colours.
//   alpha    — the More colours view lets the person edit alpha; otherwise
//              colours chosen there are opaque.
//   disabled — the picker cannot be opened and no swatch can be chosen; the
//              control is also not focusable or activatable.
Color_Picker :: struct {
	id:       Object_Id,
	kind:     Color_Picker_Kind,
	swatches: []Color_Swatch,
	value:    Maybe(Color),
	alpha:    bool,
	disabled: bool,
}

// Color_Picker_View is what an open picker shows.
Color_Picker_View :: enum u8 {
	Palette,
	Custom,
}

// Color_Picker_Field is the part of the More colours view that has the
// keyboard: the hex entry, a channel, or a button.
Color_Picker_Field :: enum u8 {
	Hex,
	R,
	G,
	B,
	A,
	OK,
	Cancel,
}

// Color_Picker_Entry is a picker after the host resolved it against a frame.
// swatches holds only the swatches that passed validation (host storage).
// expanded reports whether the person has it open in this window; view and
// draft (the colour the More colours view would commit) and field are
// meaningful only while expanded.
Color_Picker_Entry :: struct {
	id:       Object_Id,
	kind:     Color_Picker_Kind,
	swatches: []Color_Swatch,
	value:    Maybe(Color),
	alpha:    bool,
	disabled: bool,
	expanded: bool,
	view:     Color_Picker_View,
	draft:    Color,
	field:    Color_Picker_Field,
}

// color_picker_of returns the resolved picker bound to the control id. A
// semantic or accessibility adapter maps it to a button with a popup whose
// value is the current colour (see docs/color-picker.md).
color_picker_of :: proc(frame: Frame, id: Object_Id) -> (entry: Color_Picker_Entry, ok: bool) {
	for e in frame.color_pickers {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// color_swatch_of finds a resolved swatch by ID, the picker that lists it, and
// whether it equals the picker's current value.
color_swatch_of :: proc(frame: Frame, swatch_id: Object_Id) -> (picker: Color_Picker_Entry, swatch: Color_Swatch, selected: bool, ok: bool) {
	for e in frame.color_pickers {
		for s in e.swatches {
			if s.info.id == swatch_id {
				v, has := e.value.?
				return e, s, has && v == s.color, true
			}
		}
	}
	return {}, {}, false, false
}

// color_hex formats c as "#RRGGBB", or "#RRGGBBAA" when with_alpha is set,
// into buf and returns the written slice of it.
color_hex :: proc(buf: []u8, c: Color, with_alpha: bool) -> string {
	digits := "0123456789ABCDEF"
	n := with_alpha ? 9 : 7
	if len(buf) < n {
		return ""
	}
	buf[0] = '#'
	vals := [4]u8{c.r, c.g, c.b, c.a}
	for i in 0 ..< (n - 1) / 2 {
		buf[1 + i * 2] = digits[vals[i] >> 4]
		buf[2 + i * 2] = digits[vals[i] & 15]
	}
	return string(buf[:n])
}

// color_parse_hex accepts "#RGB", "#RRGGBB" or "#RRGGBBAA" (the "#" is
// optional, digits are case-insensitive). Without an alpha part the colour is
// opaque.
color_parse_hex :: proc(s: string) -> (c: Color, ok: bool) {
	t := s
	if len(t) > 0 && t[0] == '#' {
		t = t[1:]
	}
	nib :: proc(b: u8) -> (u8, bool) {
		switch b {
		case '0' ..= '9': return b - '0', true
		case 'a' ..= 'f': return b - 'a' + 10, true
		case 'A' ..= 'F': return b - 'A' + 10, true
		}
		return 0, false
	}
	vals := [4]u8{0, 0, 0, 255}
	switch len(t) {
	case 3:
		for i in 0 ..< 3 {
			v := nib(t[i]) or_return
			vals[i] = v * 17
		}
	case 6, 8:
		for i in 0 ..< len(t) / 2 {
			hi := nib(t[i * 2]) or_return
			lo := nib(t[i * 2 + 1]) or_return
			vals[i] = hi << 4 | lo
		}
	case:
		return {}, false
	}
	return {vals[0], vals[1], vals[2], vals[3]}, true
}
