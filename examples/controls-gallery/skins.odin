package main

// The skins page (#314): three skins built from token sets alone, switched
// live with the buttons on the page (or --skin NAME at startup). Every
// control in the window, the gallery's own toolbar and entry list too,
// restyles in the next frame.
//
//   flat      a flat modern look, light and dark variants
//   bevelled  a classic look: raised and inset bevels over gradients
//   textured  tiled paper; nine-slice linen panels, buttons, fields and cards
//
// The textured skin's images are drawn here in code. Build with
// -define:GALLERY_LOW_CONTRAST_SKIN=true to register a fourth skin, "murky",
// whose muted text is too faint: dagda verify fails it (docs/skins.md).

import "core:fmt"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

GALLERY_LOW_CONTRAST_SKIN :: #config(GALLERY_LOW_CONTRAST_SKIN, false)

SKIN_NAMES :: [?]string{controls.DEFAULT_SKIN, "flat", "bevelled", "textured"}
SKIN_LABELS :: [?]string{"Default", "Flat", "Bevelled", "Textured"}

// Image IDs for the textured skin (App.images).
IMG_PAPER :: u64(901)
IMG_BUTTON :: u64(903)
IMG_BUTTON_HOVER :: u64(904)
IMG_BUTTON_PRESSED :: u64(905)
IMG_BUTTON_DISABLED :: u64(906)
IMG_FIELD :: u64(907)
IMG_CARD :: u64(908)
IMG_WORDMARK :: u64(920)

// The Dagda wordmark, one colour; the sidebar tints it with the heading colour.
wordmark_svg := #load("../../assets/brand/dagda-wordmark.svg")
IMG_PANEL :: u64(909)
IMAGE_COUNT :: 9

// Nine-slice art is 12x12 pixels with 4-pixel corners.
SLICE_PX :: 12
SLICE_INSET :: 4

Skin_Art :: struct {
	paper:   [16 * 16 * 4]u8,
	panel:   [16 * 16 * 4]u8, // linen with a 1-pixel rim, nine-slice, centre tiled
	nine:    [6][SLICE_PX * SLICE_PX * 4]u8, // button x4, field, card
	images:  [IMAGE_COUNT]sdlhost.Image_Source,
	// Gradient stops are borrowed by the registered skins.
	control_stops, hover_stops, pressed_stops, raised_stops, sheet_stops: [3]dagda.Gradient_Stop,
}

hex :: proc(v: u32, a: u8 = 255) -> dagda.Color {
	return {u8(v >> 16), u8(v >> 8), u8(v), a}
}

// skin_art_init draws the textured skin's images and fills the image table.
skin_art_init :: proc(art: ^Skin_Art) {
	put :: proc(px: []u8, w, x, y: int, c: dagda.Color) {
		i := (y * w + x) * 4
		px[i], px[i + 1], px[i + 2], px[i + 3] = c.r, c.g, c.b, c.a
	}
	// Paper: a fixed speckle between two warm tones.
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			h := u32(x * 7 + y * 13 + (x * y) % 5) % 9
			c := h < 2 ? hex(0xDCCFB1) : h < 5 ? hex(0xE4D9BF) : hex(0xE9DFC8)
			put(art.paper[:], 16, x, y, c)
		}
	}
	// Panels: the linen weave inside a 1-pixel rim; the 8x8 centre tiles.
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			weave := (x / 2 + y / 2) % 2 == 0
			c := weave ? hex(0xF1E9D6) : hex(0xEBE2CC)
			if x == 0 || y == 0 || x == 15 || y == 15 {
				c = hex(0xB9A27C)
			}
			if (x == 0 || x == 15) && (y == 0 || y == 15) {
				c = {}
			}
			put(art.panel[:], 16, x, y, c)
		}
	}
	// Buttons: a 1-pixel rim, transparent corner pixels, a lit top half and
	// a deeper bottom half. Fields: an inset rim. Cards: a double rim.
	Nine :: struct { rim, top, bottom, light: dagda.Color, inset: bool }
	arts := [6]Nine{
		{hex(0x5A4632), hex(0xE6D0A4), hex(0xDCC28F), hex(0xF6EBD2), false}, // button
		{hex(0x5A4632), hex(0xEFDDB8), hex(0xE6D0A4), hex(0xFBF3E1), false}, // hover
		{hex(0x5A4632), hex(0xC9AD74), hex(0xD3B985), hex(0xA88C55), true},  // pressed
		{hex(0x9A8E7E), hex(0xE2DCCF), hex(0xDAD3C4), hex(0xEEE9DF), false}, // disabled
		{hex(0x8C7550), hex(0xFFFBF0), hex(0xFFFBF0), hex(0xC9B48E), true},  // field
		{hex(0x6B5435), hex(0xF6F0E1), hex(0xF6F0E1), hex(0xC9A86A), false}, // card
	}
	for a, k in arts {
		px := art.nine[k][:]
		for y in 0 ..< SLICE_PX {
			for x in 0 ..< SLICE_PX {
				c := y < SLICE_PX / 2 ? a.top : a.bottom
				edge := x == 0 || y == 0 || x == SLICE_PX - 1 || y == SLICE_PX - 1
				inner := x == 1 || y == 1 || x == SLICE_PX - 2 || y == SLICE_PX - 2
				switch {
				case edge:
					c = a.rim
				case inner && k == 5:
					c = a.light // the card's gold inner line
				case inner && a.inset && (x == 1 || y == 1):
					c = a.light // inset: shade the top and left
				case inner && !a.inset && (x == 1 || y == 1):
					c = a.light // raised: light the top and left
				}
				corner := (x == 0 || x == SLICE_PX - 1) && (y == 0 || y == SLICE_PX - 1)
				if corner && k != 5 {
					c = {}
				}
				put(px, SLICE_PX, x, y, c)
			}
		}
	}
	art.images[0] = {id = IMG_PAPER, format = .RGBA, width = 16, height = 16, bytes = art.paper[:]}
	art.images[1] = {id = IMG_PANEL, format = .RGBA, width = 16, height = 16, bytes = art.panel[:]}
	ids := [6]u64{IMG_BUTTON, IMG_BUTTON_HOVER, IMG_BUTTON_PRESSED, IMG_BUTTON_DISABLED, IMG_FIELD, IMG_CARD}
	for id, k in ids {
		art.images[2 + k] = {id = id, format = .RGBA, width = SLICE_PX, height = SLICE_PX, bytes = art.nine[k][:]}
	}
	art.images[8] = {id = IMG_WORDMARK, format = .SVG, bytes = wordmark_svg, sampling = .Smooth}
	art.control_stops = {{0, hex(0xF4F2EE)}, {0.5, hex(0xD4D0C8)}, {1, hex(0xBEBAB2)}}
	art.hover_stops = {{0, hex(0xFFFFFF)}, {0.5, hex(0xE2DED6)}, {1, hex(0xCCC8C0)}}
	art.pressed_stops = {{0, hex(0xB4B0A8)}, {0.5, hex(0xC8C4BC)}, {1, hex(0xD4D0C8)}}
	art.raised_stops = {{0, hex(0xE4E0D8)}, {0.3, hex(0xD4D0C8)}, {1, hex(0xCCC8C0)}}
	art.sheet_stops = {{0, hex(0xC8C8C8)}, {0.5, hex(0xC0C0C0)}, {1, hex(0xB4B4B4)}}
}

nine_slice :: proc(id: u64) -> dagda.Surface_Image {
	return {id = id, fit = .Nine_Slice, slice_left = SLICE_INSET, slice_top = SLICE_INSET, slice_right = SLICE_INSET, slice_bottom = SLICE_INSET}
}

vertical :: proc(stops: []dagda.Gradient_Stop) -> dagda.Gradient {
	return {kind = .Linear, angle_degrees = 90, stops = stops}
}

flat_skin :: proc() -> controls.Skin {
	light := controls.tokens(.Light)
	light.sheet, light.surface, light.surface_raised, light.surface_sunken = hex(0xF7F7F5), hex(0xFFFFFF), hex(0xFFFFFF), hex(0xEFEFEA)
	light.border, light.border_strong = hex(0xDCDCD5), hex(0x6E6E66)
	light.control_border, light.text_heading = hex(0xCFCFC7), hex(0x161614)
	light.text, light.text_muted = hex(0x1F1F1C), hex(0x5C5C55)
	light.accent, light.accent_hover, light.accent_pressed = hex(0x0F766E), hex(0x0D6961), hex(0x0B5952)
	light.control, light.control_hover, light.control_pressed = hex(0xEEEEE8), hex(0xE4E4DD), hex(0xD8D8D0)
	light.selection, light.selection_text, light.hover = hex(0xCCEDE9), hex(0x0B4F49), hex(0xE9E9E3)
	light.danger, light.focus = hex(0xB42318), hex(0x0F766E)
	light.radius = 2
	dark := controls.tokens(.Dark)
	dark.sheet, dark.surface, dark.surface_raised, dark.surface_sunken = hex(0x141615), hex(0x1C1F1E), hex(0x242827), hex(0x101211)
	dark.border, dark.border_strong = hex(0x323836), hex(0x7A8481)
	dark.control_border, dark.text_heading = hex(0x3C4240), hex(0xF2F5F4)
	dark.text, dark.text_muted = hex(0xE6EAE8), hex(0x9BA6A2)
	dark.accent, dark.accent_hover, dark.accent_pressed = hex(0x0F766E), hex(0x0D6961), hex(0x0B5952)
	dark.control, dark.control_hover, dark.control_pressed = hex(0x262A29), hex(0x2F3432), hex(0x1F2221)
	dark.selection, dark.selection_text, dark.hover = hex(0x134E48), hex(0xD5F5F0), hex(0x222625)
	dark.focus = hex(0x2DD4BF)
	dark.radius = 2
	for t in ([]^controls.Tokens{&light, &dark}) {
		// Flat faces: the token colours as surfaces, and a soft shadow
		// under raised surfaces (dialogs, slider knobs).
		t.surfaces.control = dagda.Surface{color = t.control}
		t.surfaces.control_hover = dagda.Surface{color = t.control_hover}
		t.surfaces.control_pressed = dagda.Surface{color = t.control_pressed}
		t.surfaces.surface_raised = dagda.Surface{
			color  = t.surface_raised,
			shadow = dagda.Shadow{offset = {0, 4}, blur = 12, color = {0, 0, 0, 70}},
		}
	}
	return {name = "flat", light = light, dark = dark}
}

bevelled_skin :: proc(art: ^Skin_Art) -> controls.Skin {
	t := controls.tokens(.Light)
	t.sheet, t.surface, t.surface_raised, t.surface_sunken = hex(0xC0C0C0), hex(0xD4D0C8), hex(0xD4D0C8), hex(0xFFFFFF)
	// The bevels draw every rim, so the border token is transparent: a
	// border stroke would cover the bevel's outer pixel.
	t.border, t.border_strong = hex(0x808080, 0), hex(0x404040)
	t.control_border = t.border // the bevel is the edge
	t.text, t.text_muted = hex(0x000000), hex(0x303030)
	t.accent, t.accent_hover, t.accent_pressed, t.text_on_accent = hex(0x000080), hex(0x0000A0), hex(0x000060), hex(0xFFFFFF)
	t.control, t.control_hover, t.control_pressed = hex(0xD4D0C8), hex(0xE2DED6), hex(0xC4C0B8)
	t.selection, t.selection_text, t.hover = hex(0x000080), hex(0xFFFFFF), hex(0xDCD8D0)
	t.danger, t.danger_text, t.focus = hex(0x800000), hex(0xFFFFFF), hex(0x000000)
	t.radius = 0
	raised := dagda.Bevel{light = hex(0xFFFFFF), dark = hex(0x404040), width = 2, kind = .Raised}
	thin := dagda.Bevel{light = hex(0xFFFFFF), dark = hex(0x808080), width = 1, kind = .Raised}
	inset := raised
	inset.kind = .Inset
	t.surfaces = {
		sheet            = dagda.Surface{color = t.sheet, gradient = vertical(art.sheet_stops[:])},
		surface          = dagda.Surface{color = t.surface, bevel = thin},
		surface_raised   = dagda.Surface{
			color    = t.surface_raised,
			gradient = vertical(art.raised_stops[:]),
			bevel    = raised,
			shadow   = dagda.Shadow{offset = {4, 4}, color = {0, 0, 0, 90}},
		},
		surface_sunken   = dagda.Surface{color = t.surface_sunken, bevel = dagda.Bevel{light = hex(0xFFFFFF), dark = hex(0x808080), width = 2, kind = .Inset}},
		control          = dagda.Surface{color = t.control, gradient = vertical(art.control_stops[:]), bevel = raised},
		control_hover    = dagda.Surface{color = t.control_hover, gradient = vertical(art.hover_stops[:]), bevel = raised},
		control_pressed  = dagda.Surface{color = t.control_pressed, gradient = vertical(art.pressed_stops[:]), bevel = inset},
		control_disabled = dagda.Surface{color = t.control, bevel = thin},
	}
	return {name = "bevelled", light = t}
}

textured_skin :: proc() -> controls.Skin {
	t := controls.tokens(.Light)
	t.sheet, t.surface, t.surface_raised, t.surface_sunken = hex(0xE4D9BF), hex(0xEFE7D3), hex(0xF6F0E1), hex(0xFFFBF0)
	// The nine-slice art draws its own rims, so the border token is
	// transparent: a border stroke would cover the art's outer pixel.
	t.border, t.border_strong = hex(0xB9A27C, 0), hex(0x6B5435)
	t.control_border = t.border // the nine-slice rim is the edge
	t.text, t.text_muted = hex(0x2B1D0E), hex(0x5A4630)
	t.accent, t.accent_hover, t.accent_pressed, t.text_on_accent = hex(0x8B4513), hex(0x7A3C10), hex(0x66320D), hex(0xFFF8EC)
	t.control, t.control_hover, t.control_pressed = hex(0xDCC28F), hex(0xE6D0A4), hex(0xC9AD74)
	t.selection, t.selection_text, t.hover = hex(0xE9D3A6), hex(0x3A2610), hex(0xE7DCC2)
	t.danger, t.danger_text, t.focus = hex(0x9B1C1C), hex(0xFFFFFF), hex(0x8B4513)
	t.radius = 4
	// Image surfaces leave their colour transparent, so a button's
	// transparent corner pixels show the sheet; contrast is then measured
	// against the flat token (docs/skins.md).
	t.surfaces = {
		sheet            = dagda.Surface{image = dagda.Surface_Image{id = IMG_PAPER, fit = .Tile}},
		surface          = dagda.Surface{image = dagda.Surface_Image{id = IMG_PANEL, fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4, slice_tile_center = true}},
		surface_raised   = dagda.Surface{image = nine_slice(IMG_CARD), shadow = dagda.Shadow{offset = {0, 3}, blur = 8, color = {60, 40, 10, 80}}},
		surface_sunken   = dagda.Surface{image = nine_slice(IMG_FIELD)},
		control          = dagda.Surface{image = nine_slice(IMG_BUTTON)},
		control_hover    = dagda.Surface{image = nine_slice(IMG_BUTTON_HOVER)},
		control_pressed  = dagda.Surface{image = nine_slice(IMG_BUTTON_PRESSED)},
		control_disabled = dagda.Surface{image = nine_slice(IMG_BUTTON_DISABLED)},
	}
	return {name = "textured", light = t}
}

// murky_skin is deliberately unreadable: muted text on its surfaces is
// far below 4.5:1, so dagda verify reports skin_contrast.
murky_skin :: proc() -> controls.Skin {
	t := controls.tokens(.Light)
	t.text_muted = hex(0xB4B4B4)
	return {name = "murky", light = t}
}

register_gallery_skins :: proc(m: ^Model) {
	skin_art_init(&m.art)
	// The Ui borrows the table: it lives in the model with the art.
	m.skins[0] = flat_skin()
	m.skins[1] = bevelled_skin(&m.art)
	m.skins[2] = textured_skin()
	n := 3
	when GALLERY_LOW_CONTRAST_SKIN {
		m.skins[3] = murky_skin()
		n = 4
	}
	if err, at := controls.set_skins(&m.ui, m.skins[:n]); err != .None {
		panic(fmt.tprintf("gallery skin %d refused: %v", at, err))
	}
}

// build_skins is the skins page: a skin picker, then a sample of every
// kind of control in one or two columns, leaving out what would not fit
// on the stage.
build_skins :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	h := controls.px(t, t.control_h)
	g := controls.px(t, t.gap)
	w := min(r.width, controls.px(t, 280))
	names := SKIN_NAMES
	labels := SKIN_LABELS
	roles := SKIN_ROLES
	current := controls.current_skin(ui)
	picks: [len(SKIN_NAMES)]Bar_Item
	for name, i in names {
		picks[i] = {info = {cid(entry, 1 + i), roles[i]}, text = labels[i], toggle = name == current}
	}
	top := r.y + wrapped_toolbar(ui, cid(entry, 0), "gallery.skins", {r.x, r.y, min(r.width, controls.px(t, 460)), 0}, picks[:]) + g
	// The field, the panel and the size menu go in a second column when there
	// is room; otherwise everything is one column and the page scrolls.
	x2, y := r.x, top
	two := r.width >= 2 * w + g
	if two {
		x2 = r.x + w + g
	}
	bw := (w - g) / 2
	controls.button(ui, {cid(entry, 10), "skins.save"}, {r.x, y, bw, h}, "Save")
	controls.button(ui, {cid(entry, 11), "skins.continue"}, {r.x + bw + g, y, bw, h}, "Continue", .Primary)
	y += h + g
	controls.checkbox(ui, {cid(entry, 12), "skins.checkbox"}, {r.x, y, w, h}, "Snap to grid", m.skin_check)
	y += h + g / 2
	controls.toggle_switch(ui, {cid(entry, 13), "skins.switch"}, {r.x, y, w, h}, "Autosave", m.skin_switch)
	y += h + g / 2
	controls.slider(ui, {cid(entry, 14), "skins.slider"}, {r.x, y, w, h}, m.skin_slider, 0, 100)
	y += h + g
	if two {
		y = top
	}
	fh := controls.px(t, 72)
	controls.text_input(ui, {cid(entry, 15), "skins.field"}, {x2, y, w, fh}, "Title", field_text(&m.skin_field), "Untitled")
	y += fh + g
	ph := controls.px(t, 48)
	// A panel in the skin's surface role, its label inside.
	controls.panel(ui, cid(entry, 16), {x2, y, w, ph})
	controls.label(ui, {cid(entry, 17), "pane.label"}, {x2 + controls.px(t, 12), y + controls.px(t, 8), w - controls.px(t, 24), controls.px(t, 20)}, "A panel", .Caption)
	y += ph + g
	// A list dropdown: its open list is host chrome, painted with the
	// skin's chrome surfaces (skin_palette).
	sizes := SIZE_TEXTS
	controls.button(ui, {SIZE_BUTTON_ID(entry), "skins.size"}, {x2, y, bw, h}, sizes[m.skin_size])
	for &o, i in m.size_opts {
		o = {info = {cid(entry, 31 + i), "skins.size.option"}, text = sizes[i]}
	}
	m.dropdowns[0] = {id = SIZE_BUTTON_ID(entry), kind = .List, options = m.size_opts[:], selected = cid(entry, 31 + m.skin_size)}
}

SIZE_TEXTS :: [3]string{"Size 12", "Size 14", "Size 18"}

SIZE_BUTTON_ID :: proc(entry: int) -> dagda.Object_Id {
	return cid(entry, 30)
}

// on_dropdown takes a size from the skins page's dropdown.
on_dropdown :: proc(user_data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	m := (^Model)(user_data)
	if choice.kind != .Option {
		return .Refused
	}
	if choice.option_id == SCALE_100 || choice.option_id == SCALE_150 || choice.option_id == SCALE_200 {
		_ = handle(m, choice.option_id, .Activate)
		return .Accepted
	}
	if choice.option_id >= page_option_id(0) && choice.option_id < page_option_id(ENTRY_COUNT) {
		_ = handle(m, row_id(int(choice.option_id - page_option_id(0))), .Activate)
		return .Accepted
	}
	for i in 0 ..< len(m.size_opts) {
		if choice.option_id == cid(m.entry, 31 + i) {
			m.skin_size = i
			sizes := SIZE_TEXTS
			set_status(m, "%s", sizes[i])
			return .Accepted
		}
	}
	return .Refused
}

SKIN_ROLES :: [len(SKIN_NAMES)]string{"gallery.skin.default", "gallery.skin.flat", "gallery.skin.bevelled", "gallery.skin.textured"}

// skin_pick handles a press on one of the skin picker's buttons.
skin_pick :: proc(m: ^Model, entry: int, id: dagda.Object_Id) -> bool {
	names := SKIN_NAMES
	for name, i in names {
		if id == cid(entry, 1 + i) {
			controls.use_skin(&m.ui, name)
			set_status(m, "Skin %s", controls.current_skin(&m.ui))
			return true
		}
	}
	return false
}
