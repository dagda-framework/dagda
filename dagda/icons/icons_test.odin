#+test
package icons

import "core:strings"
import "core:testing"

@(test)
test_all_icons_have_unique_names_and_valid_svg_envelope :: proc(t: ^testing.T) {
	testing.expect(t, count() >= 60, "expected a comprehensive bundled icon set")
	seen := make(map[string]Icon)
	defer delete(seen)

	total_bytes := 0
	for ic in Icon {
		if ic == .None {
			testing.expect_value(t, name(ic), "")
			testing.expect_value(t, svg(ic), "")
			testing.expect_value(t, image_id(ic), u64(0))
			continue
		}
		nm := name(ic)
		src := svg(ic)
		testing.expectf(t, len(nm) > 0, "icon %v missing name", ic)
		testing.expectf(t, !(nm in seen), "duplicate icon name %q", nm)
		seen[nm] = ic

		testing.expectf(t, strings.has_prefix(src, "<svg ") && strings.has_suffix(src, "</svg>"),
			"icon %q has malformed SVG envelope", nm)
		testing.expectf(t, strings.contains(src, `viewBox="0 0 24 24"`),
			"icon %q missing 24x24 viewBox", nm)
		total_bytes += len(src)

		// Lookup round-trip by name and case-insensitive match.
		got, ok := by_name(nm)
		testing.expectf(t, ok && got == ic, "by_name(%q) = %v, %v; want %v", nm, got, ok, ic)
		upper := strings.to_upper(nm, context.temp_allocator)
		got_u, ok_u := by_name(upper)
		testing.expectf(t, ok_u && got_u == ic, "by_name(%q) failed", upper)

		// Image ID namespace round-trip.
		id := image_id(ic)
		testing.expect(t, is_icon_image_id(id))
		dec, dok := from_image_id(id)
		testing.expectf(t, dok && dec == ic, "from_image_id(%v) = %v, %v", id, dec, dok)
	}
	// Entire bundled icon set stays compact (< 40 KiB).
	testing.expectf(t, total_bytes < 40 * 1024, "icon SVG payload unexpectedly large: %d bytes", total_bytes)

	// Aliases and unknown names.
	for pair in ([?]struct{ alias: string, want: Icon }{
		{"cut", .Scissors},
		{"edit", .Pencil},
		{"close", .Close},
		{"stop", .Stop},
		{"volume", .Volume},
		{"mute", .Volume_Mute},
		{"refresh-cw", .Refresh},
		{"delete", .Trash},
	}) {
		got, ok := by_name(pair.alias)
		testing.expectf(t, ok && got == pair.want, "alias %q: got %v (%v), want %v", pair.alias, got, ok, pair.want)
	}
	_, bad := by_name("does-not-exist")
	testing.expect(t, !bad)
	testing.expect(t, !is_icon_image_id(0))
	testing.expect(t, !is_icon_image_id(1))
	testing.expect(t, !is_icon_image_id(ICON_IMAGE_ID_BASE))
}
