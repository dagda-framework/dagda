#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_gradient_valid_and_lookup :: proc(t: ^testing.T) {
	stops := [2]Gradient_Stop{
		{position = 0, color = {0x1F, 0x3A, 0x93, 255}},
		{position = 1, color = {0x6F, 0xA8, 0xDC, 255}},
	}
	lin := Gradient{kind = .Linear, angle_degrees = 90, stops = stops[:]}
	testing.expect(t, gradient_valid(lin))

	rad := Gradient{kind = .Radial, center = {0.5, 0.5}, radius = 0.5, stops = stops[:]}
	testing.expect(t, gradient_valid(rad))

	// Invalid: fewer than 2 stops, radius <= 0, non-finite values.
	testing.expect(t, !gradient_valid(Gradient{kind = .Linear, stops = stops[:1]}))
	testing.expect(t, !gradient_valid(Gradient{kind = .Radial, center = {0.5, 0.5}, radius = 0, stops = stops[:]}))
	testing.expect(t, !gradient_valid(Gradient{kind = .Radial, center = {0.5, 0.5}, radius = -0.2, stops = stops[:]}))

	entries := [1]Element_Gradient{{id = 0, gradient = lin}}
	frame := Frame{gradients = entries[:]}
	got, ok := gradient_of(frame, 0)
	testing.expect(t, ok)
	testing.expect_value(t, got.kind, Gradient_Kind.Linear)
	testing.expect_value(t, got.angle_degrees, f32(90))
	_, missing := gradient_of(frame, 99)
	testing.expect(t, !missing)
}

@(test)
test_gradient_linear_and_radial_math :: proc(t: ^testing.T) {
	// 90° vertical on 1280x720: top row t=0, bottom row t=1, mid t=0.5.
	testing.expect_value(t, gradient_linear_t(0.5, 0.0, 1280, 720, 90), f32(0))
	testing.expect_value(t, gradient_linear_t(0.5, 1.0, 1280, 720, 90), f32(1))
	testing.expect_value(t, gradient_linear_t(0.0, 0.5, 1280, 720, 90), f32(0.5))

	// 0° horizontal: left t=0, right t=1.
	testing.expect_value(t, gradient_linear_t(0.0, 0.5, 400, 100, 0), f32(0))
	testing.expect_value(t, gradient_linear_t(1.0, 0.5, 400, 100, 0), f32(1))

	// 180° reversed horizontal: left t=1, right t=0.
	testing.expect_value(t, gradient_linear_t(0.0, 0.5, 400, 100, 180), f32(1))
	testing.expect_value(t, gradient_linear_t(1.0, 0.5, 400, 100, 180), f32(0))

	// 45° diagonal on non-square 400x100: top-left t=0, bottom-right t=1.
	testing.expect_value(t, gradient_linear_t(0.0, 0.0, 400, 100, 45), f32(0))
	testing.expect_value(t, gradient_linear_t(1.0, 1.0, 400, 100, 45), f32(1))

	// Radial: centre t=0, edge at distance=radius t=1, beyond clamped to 1.
	testing.expect_value(t, gradient_radial_t(0.5, 0.5, {0.5, 0.5}, 0.5), f32(0))
	testing.expect_value(t, gradient_radial_t(1.0, 0.5, {0.5, 0.5}, 0.5), f32(1))
	testing.expect_value(t, gradient_radial_t(1.0, 1.0, {0.5, 0.5}, 0.5), f32(1))

	// Multi-stop sampling including alpha and exact endpoints.
	stops := [3]Gradient_Stop{
		{position = 0.0, color = {0x1F, 0x3A, 0x93, 255}},
		{position = 0.5, color = {0x47, 0x71, 0xB8, 128}},
		{position = 1.0, color = {0x6F, 0xA8, 0xDC, 0}},
	}
	testing.expect_value(t, gradient_sample_stops(stops[:], 0.0), stops[0].color)
	testing.expect_value(t, gradient_sample_stops(stops[:], 0.5), stops[1].color)
	testing.expect_value(t, gradient_sample_stops(stops[:], 1.0), stops[2].color)
}
