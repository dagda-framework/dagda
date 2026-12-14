package driver

import "core:strings"
import "dagda:dagda"

// write_popover adds the shown popover (#346) to inspect: on its panel
// element "popover":{"anchor","anchor_id","side","highlighted"} (anchor_id
// only for caret and element anchors; highlighted is an item ID or null),
// and on each content element "popover_content":{"popover","item",
// "highlighted"}. Elements of a frame without a shown popover get neither.
write_popover :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	if len(frame.popovers) == 0 {
		return
	}
	if e, ok := dagda.popover_of(frame, el.info.id); ok {
		strings.write_string(b, ",\"popover\":{\"anchor\":")
		switch e.anchor {
		case .None:    strings.write_string(b, "\"none\"")
		case .Caret:   strings.write_string(b, "\"caret\"")
		case .Element: strings.write_string(b, "\"element\"")
		case .Point:   strings.write_string(b, "\"point\"")
		}
		if e.anchor == .Caret || e.anchor == .Element {
			strings.write_string(b, ",\"anchor_id\":")
			strings.write_u64(b, u64(e.anchor_id))
		}
		strings.write_string(b, ",\"side\":")
		switch e.side {
		case .Below: strings.write_string(b, "\"below\"")
		case .Above: strings.write_string(b, "\"above\"")
		case .Right: strings.write_string(b, "\"right\"")
		case .Left:  strings.write_string(b, "\"left\"")
		}
		strings.write_string(b, ",\"highlighted\":")
		if e.has_highlighted {
			strings.write_u64(b, u64(e.highlighted))
		} else {
			strings.write_string(b, "null")
		}
		strings.write_byte(b, '}')
		return
	}
	if e, ok := dagda.popover_content_of(frame, el.info.id); ok && el.info.id != e.anchor_id {
		_, highlighted, is_item := dagda.popover_item_of(frame, el.info.id)
		strings.write_string(b, ",\"popover_content\":{\"popover\":")
		strings.write_u64(b, u64(e.info.id))
		strings.write_string(b, ",\"item\":")
		strings.write_string(b, is_item ? "true" : "false")
		strings.write_string(b, ",\"highlighted\":")
		strings.write_string(b, highlighted ? "true" : "false")
		strings.write_byte(b, '}')
	}
}
