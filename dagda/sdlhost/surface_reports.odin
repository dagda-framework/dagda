package sdlhost

import "dagda:dagda"

// Surface reports (#312, #313). The driver reports each element's active
// surface. A button's changes with hover and press, which need no
// rebuild, so host_driver_frame refreshes the reports on every driver
// request. To keep that cheap, each rebuild indexes the surfaced buttons
// (their element and style) and the surfaced canvas graphics once, in one
// pass over the elements; a refresh then walks only those, and an app with
// no button, graphic or chrome surface skips it after a few length checks.

@(private = "package")
Surface_Report_Button :: struct {
	index: int, // into h.frame.elements
	id:    dagda.Object_Id,
	style: int, // into h.button_styles
}

@(private = "package")
Surface_Report_Graphic :: struct {
	index: int, // into h.app.graphics
	id:    dagda.Object_Id,
}

@(private = "package")
Surface_Report_Lookup :: struct {
	style:   int, // first button style entry for the id, or -1
	graphic: int, // first graphic with a surface for the id, or -1
	// The first element with the id, for a graphic.
	seen:    bool,
	ok:      bool,
}

// host_index_surface_reports indexes the surfaced buttons and graphics of
// the frame just built, then refreshes the reports. host_rebuild_frame
// calls it.
@(private = "package")
host_index_surface_reports :: proc(h: ^Host) {
	surface_report_index(h)
	surface_reports_fill(h)
}

// host_refresh_surface_reports rebuilds the borrowed report table from the
// index, using the pointer state button_draw paints with. Both frames share
// the host array. An app with no surfaced button or graphic, no chrome
// surface and no reports left over returns at once.
@(private = "package")
host_refresh_surface_reports :: proc(h: ^Host) {
	c := &h.surface_cache
	if len(c.report_buttons) == 0 && len(c.report_graphics) == 0 && len(h.surface_reports) == 0 && !chrome_surface_possible(h) {
		return
	}
	if !surface_report_index_current(h) {
		surface_report_index(h)
	}
	surface_reports_fill(h)
}

// chrome_surface_possible is the cheap test chrome_surface_reports starts
// with: no chrome surface in the palette, or high contrast, adds nothing.
@(private = "file")
chrome_surface_possible :: proc(h: ^Host) -> bool {
	return !chrome_high_contrast(h) && dagda.palette_has_chrome_surface(host_palette(h))
}

// surface_report_index_current reports whether every indexed element and
// table entry is still where the index says.
@(private = "file")
surface_report_index_current :: proc(h: ^Host) -> bool {
	c := &h.surface_cache
	for ref in c.report_buttons {
		if ref.index >= len(h.frame.elements) || h.frame.elements[ref.index].info.id != ref.id ||
		   ref.style >= len(h.button_styles) || h.button_styles[ref.style].id != ref.id {
			return false
		}
	}
	for ref in c.report_graphics {
		if ref.index >= len(h.app.graphics) || h.app.graphics[ref.index].id != ref.id {
			return false
		}
	}
	return true
}

@(private = "file")
surface_report_index :: proc(h: ^Host) {
	c := &h.surface_cache
	clear(&c.report_buttons)
	clear(&c.report_graphics)
	any_button := false
	for entry in h.button_styles {
		if dagda.button_style_uses_surface(entry.style) {
			any_button = true
			break
		}
	}
	any_graphic := false
	for g in h.app.graphics {
		if g.surface != nil || g.backdrop_blur != nil {
			any_graphic = true
			break
		}
	}
	if !any_button && !any_graphic {
		return
	}
	clear(&c.report_lookup)
	if any_button {
		// button_style_of: the first entry for an id wins.
		for entry, i in h.button_styles {
			if entry.id not_in c.report_lookup {
				c.report_lookup[entry.id] = {style = i, graphic = -1}
			}
		}
	}
	if any_graphic {
		for g, i in h.app.graphics {
			if g.surface == nil && g.backdrop_blur == nil {
				continue
			}
			v, found := c.report_lookup[g.id]
			if !found {
				v = {style = -1, graphic = -1}
			}
			if v.graphic < 0 {
				v.graphic = i
				c.report_lookup[g.id] = v
			}
		}
	}
	for el, i in h.frame.elements {
		v, found := &c.report_lookup[el.info.id]
		if !found {
			continue
		}
		if v.style >= 0 && el.kind == .Button && !el.window_overlay &&
		   dagda.button_style_uses_surface(h.button_styles[v.style].style) {
			_, _ = append(&c.report_buttons, Surface_Report_Button{index = i, id = el.info.id, style = v.style})
		}
		// A graphic reports on the first element with its id (dagda.find).
		if v.graphic >= 0 && !v.seen {
			v.seen = true
			if !el.window_overlay {
				#partial switch el.kind {
				case .Rectangle, .Ellipse, .Path:
					v.ok = true
				case .Frame:
					if _, has_bb := graphic_resolved_backdrop_blur(h.app.graphics[v.graphic]); has_bb {
						v.ok = true
					}
				}
			}
		}
	}
	if any_graphic {
		for g, i in h.app.graphics {
			v, found := c.report_lookup[g.id]
			if found && v.graphic == i && v.ok {
				_, _ = append(&c.report_graphics, Surface_Report_Graphic{index = i, id = g.id})
			}
		}
	}
}

@(private = "file")
surface_reports_fill :: proc(h: ^Host) {
	c := &h.surface_cache
	clear(&h.surface_reports)
	for ref in c.report_buttons {
		el := h.frame.elements[ref.index]
		style := h.button_styles[ref.style].style
		inter := button_interaction(h, el)
		state := dagda.button_surface_state(inter)
		active, has_active := dagda.button_surface_for(style, state)
		off, has_off := dagda.button_pressed_offset(style, inter.pressed)
		po: Maybe(dagda.Point) = nil
		if has_off {
			po = off
		}
		_, _ = append(&h.surface_reports, dagda.Surface_Report{
			id             = el.info.id,
			state          = state,
			pressed_offset = po,
			has_surface    = has_active,
			surface        = active,
		})
	}
	for ref in c.report_graphics {
		g := h.app.graphics[ref.index]
		surf, has_surf := g.surface.?
		if bb, has_bb := graphic_resolved_backdrop_blur(g); has_bb {
			if !has_surf {
				surf = dagda.Surface{color = g.fill, backdrop_blur = bb}
				has_surf = true
			} else if surf.backdrop_blur == nil {
				surf.backdrop_blur = bb
			}
		}
		if !has_surf {
			continue
		}
		_, _ = append(&h.surface_reports, dagda.Surface_Report{
			id          = ref.id,
			state       = .Normal,
			has_surface = true,
			surface     = surf,
		})
	}
	chrome_surface_reports(h) // #313
	h.frame.surface_reports = h.surface_reports[:]
	h.driver_frame.surface_reports = h.surface_reports[:]
	host_refresh_button_shadows(h)
}
