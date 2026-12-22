#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_window_material_names_and_parse :: proc(t: ^testing.T) {
	cases := [?]struct {
		mat:  Window_Material,
		name: string,
	}{
		{.None, "none"},
		{.Mica, "mica"},
		{.Mica_Alt, "mica_alt"},
		{.Acrylic, "acrylic"},
		{.Sidebar, "sidebar"},
		{.Window_Background, "window_background"},
		{.Popover, "popover"},
		{.Hud, "hud"},
	}
	for c in cases {
		testing.expect_value(t, window_material_name(c.mat), c.name)
		parsed, ok := window_material_parse(c.name)
		testing.expect(t, ok)
		testing.expect_value(t, parsed, c.mat)
		testing.expect_value(t, window_material_is_translucent(c.mat), c.mat != .None)
	}

	// Alias forms and invalid strings.
	m, ok := window_material_parse("mica-alt")
	testing.expect(t, ok && m == .Mica_Alt)
	m, ok = window_material_parse("window-background")
	testing.expect(t, ok && m == .Window_Background)
	m, ok = window_material_parse("opaque")
	testing.expect(t, ok && m == .None)
	_, ok = window_material_parse("glass-unknown")
	testing.expect(t, !ok)
}

@(test)
test_window_material_effective_fallback :: proc(t: ^testing.T) {
	// Supported live backend without reduce_transparency keeps requested material.
	testing.expect_value(t, window_material_effective(.Mica, false, true), Window_Material.Mica)
	testing.expect_value(t, window_material_effective(.Acrylic, false, true), Window_Material.Acrylic)
	testing.expect_value(t, window_material_effective(.Sidebar, false, true), Window_Material.Sidebar)

	// Reduce transparency always falls back to .None.
	testing.expect_value(t, window_material_effective(.Mica, true, true), Window_Material.None)
	testing.expect_value(t, window_material_effective(.Hud, true, true), Window_Material.None)

	// Unsupported / headless backend always falls back to .None.
	testing.expect_value(t, window_material_effective(.Mica, false, false), Window_Material.None)
	testing.expect_value(t, window_material_effective(.Popover, true, false), Window_Material.None)

	// .None stays .None.
	testing.expect_value(t, window_material_effective(.None, false, true), Window_Material.None)
}

@(test)
test_appearance_reduce_transparency :: proc(t: ^testing.T) {
	d := appearance_default()
	testing.expect(t, !d.reduce_transparency)

	a := d
	b := d
	testing.expect(t, appearance_equal(a, b))

	b.reduce_transparency = true
	testing.expect(t, !appearance_equal(a, b))

	a.reduce_transparency = true
	testing.expect(t, appearance_equal(a, b))

	n := appearance_normalize(b)
	testing.expect(t, n.reduce_transparency)
}

@(test)
test_material_region_active :: proc(t: ^testing.T) {
	testing.expect(t, !material_region_active({}))
	testing.expect(t, !material_region_active({id = 1, bounds = {0, 0, 200, 400}, material = .None}))
	testing.expect(t, material_region_active({id = 1, bounds = {0, 0, 200, 400}, material = .Sidebar}))
}
