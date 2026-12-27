package driver

// Driver inspect/tree serialization for inline links, entities, and inline
// image runs (#342). Elements without links or inline images emit no extra
// keys so existing snapshots and trees stay byte-identical.

import "core:strings"
import "dagda:dagda"

@(private = "file")
write_rect_object :: proc(b: ^strings.Builder, r: dagda.Rect) {
	strings.write_string(b, "{\"x\":")
	write_f32_exact(b, r.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, r.y)
	strings.write_string(b, ",\"width\":")
	write_f32_exact(b, r.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, r.height)
	strings.write_byte(b, '}')
}

// write_text_link_object writes one resolved link/entity JSON object, used
// both inside a Label's "links" array and as a top-level entry when inspect
// filters by a link role.
write_text_link_object :: proc(b: ^strings.Builder, el: dagda.Resolved_Element, link: dagda.Resolved_Text_Link) {
	strings.write_string(b, "{\"id\":")
	strings.write_u64(b, u64(link.action_id))
	strings.write_string(b, ",\"role\":")
	write_json_string(b, link.role)
	strings.write_string(b, ",\"kind\":")
	write_json_string(b, link.kind == .Entity ? "entity" : "link")
	strings.write_string(b, ",\"start\":")
	strings.write_int(b, link.start)
	strings.write_string(b, ",\"end\":")
	strings.write_int(b, link.end)
	strings.write_string(b, ",\"text\":")
	if link.start >= 0 && link.start <= link.end && link.end <= len(el.text) {
		write_json_string(b, el.text[link.start:link.end])
	} else {
		write_json_string(b, "")
	}
	if primary, has_primary := dagda.text_link_primary_rect(link); has_primary {
		strings.write_string(b, ",\"bounds\":")
		write_rect_object(b, primary)
		strings.write_string(b, ",\"rects\":[")
		if len(link.rects) > 0 {
			for r, i in link.rects {
				if i > 0 {
					strings.write_byte(b, ',')
				}
				write_rect_object(b, r)
			}
		} else {
			write_rect_object(b, primary)
		}
		strings.write_byte(b, ']')
	}
	if el.disabled {
		strings.write_string(b, ",\"disabled\":true,\"actions\":[]}")
	} else {
		strings.write_string(b, ",\"actions\":[\"activate\"]}")
	}
}

// write_text_links appends "links":[...] for a Label element with resolved
// links/entities in frame.text_links. Each entry carries its stable action
// "id", "role", "kind" ("link"|"entity"), committed UTF-8 byte range
// ("start", "end"), slice "text", primary logical window "bounds" and per-line
// "rects" (when laid out), and "actions":["activate"] (or [] when the parent
// element is disabled) so an agent can discover and invoke it through the
// built-in "invoke" op.
write_text_links :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	if len(frame.text_links) == 0 || el.kind != .Label {
		return
	}
	count := 0
	for link in frame.text_links {
		if link.id != el.info.id {
			continue
		}
		if count == 0 {
			strings.write_string(b, ",\"links\":[")
		} else {
			strings.write_byte(b, ',')
		}
		count += 1
		write_text_link_object(b, el, link)
	}
	if count > 0 {
		strings.write_byte(b, ']')
	}
}

// write_inline_images appends "inline_images":[...] for a Label element with
// resolved inline image runs in frame.inline_images.
write_inline_images :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	if len(frame.inline_images) == 0 || el.kind != .Label {
		return
	}
	count := 0
	for img in frame.inline_images {
		if img.id != el.info.id {
			continue
		}
		if count == 0 {
			strings.write_string(b, ",\"inline_images\":[")
		} else {
			strings.write_byte(b, ',')
		}
		count += 1
		strings.write_string(b, "{\"start\":")
		strings.write_int(b, img.start)
		strings.write_string(b, ",\"end\":")
		strings.write_int(b, img.end)
		strings.write_string(b, ",\"image_id\":")
		strings.write_u64(b, img.image_id)
		if len(img.alt) > 0 {
			strings.write_string(b, ",\"alt\":")
			write_json_string(b, img.alt)
		}
		if img.missing {
			strings.write_string(b, ",\"missing\":true")
		}
		if img.has_bounds {
			strings.write_string(b, ",\"width\":")
			write_f32_exact(b, img.resolved_width)
			strings.write_string(b, ",\"height\":")
			write_f32_exact(b, img.resolved_height)
			strings.write_string(b, ",\"bounds\":{\"x\":")
			write_f32_exact(b, img.bounds.x)
			strings.write_string(b, ",\"y\":")
			write_f32_exact(b, img.bounds.y)
			strings.write_string(b, ",\"width\":")
			write_f32_exact(b, img.bounds.width)
			strings.write_string(b, ",\"height\":")
			write_f32_exact(b, img.bounds.height)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, '}')
	}
	if count > 0 {
		strings.write_byte(b, ']')
	}
}

// write_matching_link_roles appends any resolved link on el whose role matches
// role_target to a role-filtered inspect reply, reporting the link itself.
write_matching_link_roles :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element, role_target: string, emitted: ^int) {
	if len(frame.text_links) == 0 || len(role_target) == 0 || el.kind != .Label {
		return
	}
	for link in frame.text_links {
		if link.id != el.info.id || link.role != role_target {
			continue
		}
		if emitted^ > 0 {
			strings.write_byte(b, ',')
		}
		write_text_link_object(b, el, link)
		emitted^ += 1
	}
}
