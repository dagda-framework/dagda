package dagda

import "base:runtime"

// Opt-in development source metadata (#168): where an element was declared.
//
// Design (coordinated schema for #165): public element literals do NOT grow
// a member — Element, Canvas_Element and Resolved_Element keep their exact
// pre-#168 shape and arity, so existing positional literals compile
// unchanged. Source sites live in an optional per-ID table instead:
//
//   - declare_element / declare_canvas_element build an element literal
//     exactly as before and, as a second return, a Source_Location_Entry
//     captured from #caller_location on the declaration line.
//   - The app keeps the entries in its own array and lends them to the host
//     (sdlhost.App.source_locations) or to resolve_with_source_locations /
//     resolve_canvas_with_source_locations; the frame borrows the table
//     (Frame.source_locations, like label_styles/tooltips) and
//     frame_destroy does not free it.
//   - Driver inspect reports "source":{"file","line","column"} per element
//     only when a set entry matches its ID; otherwise the key is omitted and
//     existing consumers see no change. Those three field names are the
//     contract other tools (e.g. `dagda verify`, #165) consume.
//
// Release cost: recording and storage are compile-gated by
// DAGDA_SOURCE_LOCATIONS (default off). With it off: the source table
// member on Frame and sdlhost.App is a zero-sized type (verified
// byte-identical sizes for Element,
// Canvas_Element, Resolved_Element, Frame and App), the declare helpers
// return zero entries, lookups/inspect/host attachment are compiled out,
// manual entries are ignored, and inspect output is unchanged. Enable in
// development with:
//
//	./scripts/odin.sh build <app> -collection:dagda=. -define:DAGDA_SOURCE_LOCATIONS=true
SOURCE_LOCATIONS_ENABLED :: #config(DAGDA_SOURCE_LOCATIONS, false)

// Source_Location is one declaration site. The zero value means unrecorded.
// Field names match the driver inspect JSON exactly.
Source_Location :: struct {
	file:   string, // source file as the compiler saw it (borrowed, static)
	line:   int,    // 1-based
	column: int,    // 1-based
}

// Source_Locations_Table is the borrowed per-ID table type carried by
// Frame/App. In release builds it is a zero-sized struct: the member name
// stays (so shared code compiles in both modes) but it occupies no storage,
// holds no entries, and is never searched.
when SOURCE_LOCATIONS_ENABLED {
	Source_Locations_Table :: []Source_Location_Entry
} else {
	Source_Locations_Table :: struct {}
}

// Source_Location_Entry binds a declaration site to one stable element ID.
Source_Location_Entry :: struct {
	id:     Object_Id,
	source: Source_Location,
}

source_location_is_set :: proc(s: Source_Location) -> bool {
	return s.file != "" && s.line > 0
}

// source_location_from converts a runtime caller location, honouring the
// DAGDA_SOURCE_LOCATIONS opt-in: when disabled it returns the zero value so
// release builds record nothing.
source_location_from :: proc(loc: runtime.Source_Code_Location) -> Source_Location {
	when !SOURCE_LOCATIONS_ENABLED {
		return {}
	} else {
		return {file = loc.file_path, line = int(loc.line), column = int(loc.column)}
	}
}

// The declare/annotation procs are compile-time selected. In release builds
// (no DAGDA_SOURCE_LOCATIONS) their signatures have no #caller_location
// parameter at all, so a call site never materialises a source file path or
// line/column into the binary; in dev builds the default
// loc := #caller_location captures the declaration line. Call sites are
// identical in both modes (they never pass loc explicitly).
when SOURCE_LOCATIONS_ENABLED {
	// source_annotation records one element's declaration site without
	// changing how the element itself is declared. Prefer declare_element /
	// declare_canvas_element, which capture the element's own declaration line.
	source_annotation :: proc(id: Object_Id, loc := #caller_location) -> Source_Location_Entry {
		return {id = id, source = source_location_from(loc)}
	}

	// declare_element declares a flow Element (same literal as before) and
	// returns its source entry, captured on this call's line:
	//
	//	el, src := dagda.declare_element({id = 1, role = "app.value"}, .Label, text)
	declare_element :: proc(info: Object_Info, kind: Element_Kind, text: string, loc := #caller_location) -> (Element, Source_Location_Entry) {
		return {info = info, kind = kind, text = text}, {id = info.id, source = source_location_from(loc)}
	}

	// declare_canvas_element is declare_element for a Canvas_Element:
	//
	//	c.elements[0], c.sources[0] = dagda.declare_canvas_element({id = 1, role = "app.value"}, .Label, text, {})
	declare_canvas_element :: proc(info: Object_Info, kind: Element_Kind, text: string, bounds: Rect, loc := #caller_location) -> (Canvas_Element, Source_Location_Entry) {
		return {info = info, kind = kind, text = text, bounds = bounds}, {id = info.id, source = source_location_from(loc)}
	}

	// annotate_element / annotate_canvas_element wrap an existing element
	// literal unchanged and return it with its source entry, for apps that
	// prefer declaring the literal itself (field names stay visible):
	//
	//	el, src := dagda.annotate_canvas_element({info = {id = 2, role = "app.go"}, kind = .Button, text = "Go", bounds = {}})
	annotate_element :: proc(el: Element, loc := #caller_location) -> (Element, Source_Location_Entry) {
		return el, {id = el.info.id, source = source_location_from(loc)}
	}

	annotate_canvas_element :: proc(el: Canvas_Element, loc := #caller_location) -> (Canvas_Element, Source_Location_Entry) {
		return el, {id = el.info.id, source = source_location_from(loc)}
	}
} else {
	source_annotation :: proc(id: Object_Id) -> Source_Location_Entry {
		return {id = id}
	}

	declare_element :: proc(info: Object_Info, kind: Element_Kind, text: string) -> (Element, Source_Location_Entry) {
		return {info = info, kind = kind, text = text}, {id = info.id}
	}

	declare_canvas_element :: proc(info: Object_Info, kind: Element_Kind, text: string, bounds: Rect) -> (Canvas_Element, Source_Location_Entry) {
		return {info = info, kind = kind, text = text, bounds = bounds}, {id = info.id}
	}

	annotate_element :: proc(el: Element) -> (Element, Source_Location_Entry) {
		return el, {id = el.info.id}
	}

	annotate_canvas_element :: proc(el: Canvas_Element) -> (Canvas_Element, Source_Location_Entry) {
		return el, {id = el.info.id}
	}
}

// source_location_of returns the recorded declaration site for id in a
// frame's borrowed source table. First matching entry wins. Release builds
// compile this to an unconditional miss: no table exists and nothing is
// searched, even if a caller built entries by hand.
source_location_of :: proc(frame: Frame, id: Object_Id) -> (Source_Location, bool) {
	when !SOURCE_LOCATIONS_ENABLED {
		return {}, false
	} else {
		for entry in frame.source_locations {
			if entry.id == id && source_location_is_set(entry.source) {
				return entry.source, true
			}
		}
		return {}, false
	}
}

// resolve_with_source_locations is resolve with a borrowed per-ID source
// table attached to the frame (frame_destroy does not free it).
resolve_with_source_locations :: proc(view: View, viewport: Size, sources: []Source_Location_Entry, allocator := context.allocator) -> (Frame, bool) {
	frame, ok := resolve(view, viewport, allocator)
	when SOURCE_LOCATIONS_ENABLED {
		if ok {
			frame.source_locations = sources
		}
	}
	return frame, ok
}

// resolve_canvas_with_source_locations is resolve_canvas with a borrowed
// per-ID source table attached to the frame.
resolve_canvas_with_source_locations :: proc(canvas: Canvas, viewport: Size, sources: []Source_Location_Entry, allocator := context.allocator) -> (Frame, bool) {
	frame, ok := resolve_canvas(canvas, viewport, allocator)
	when SOURCE_LOCATIONS_ENABLED {
		if ok {
			frame.source_locations = sources
		}
	}
	return frame, ok
}
