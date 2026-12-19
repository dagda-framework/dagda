package installer_ui

import "core:math"

// DEMO_ICON_SIZE is 192px (@2x for a 96x96 logical point icon).
DEMO_ICON_SIZE :: 192

@(private = "file")
sdf_rounded_box :: proc(px, py, bx, by, r: f32) -> f32 {
	qx := abs(px) - bx + r
	qy := abs(py) - by + r
	mx := max(qx, 0)
	my := max(qy, 0)
	return math.sqrt(mx * mx + my * my) + min(max(qx, qy), 0) - r
}

@(private = "file")
smoothstep :: proc(edge0, edge1, x: f32) -> f32 {
	t := clamp((x - edge0) / (edge1 - edge0), 0, 1)
	return t * t * (3 - 2 * t)
}

@(private = "file")
lerp_f32 :: proc(a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

// make_demo_icon generates a calm, anti-aliased 192x192 (@2x) RGBA app icon:
// a rounded square with a soft blue-indigo gradient, subtle top rim highlight,
// and a crisp geometric emblem. Caller owns the returned slice.
make_demo_icon :: proc(allocator := context.allocator) -> []u8 {
	size :: DEMO_ICON_SIZE
	buf := make([]u8, size * size * 4, allocator)
	half := f32(size) * 0.5
	box_half := f32(size) * 0.46
	corner_r := f32(size) * 0.22

	// 2x2 supersampling per pixel for silky edges at 1x and 2x.
	offsets := [4][2]f32{{-0.25, -0.25}, {0.25, -0.25}, {-0.25, 0.25}, {0.25, 0.25}}

	for y in 0 ..< size {
		for x in 0 ..< size {
			r_acc, g_acc, b_acc, a_acc: f32
			for off in offsets {
				fx := f32(x) + 0.5 + off[0]
				fy := f32(y) + 0.5 + off[1]
				cx := fx - half
				cy := fy - half

				// Outer rounded-square coverage.
				d_outer := sdf_rounded_box(cx, cy, box_half, box_half, corner_r)
				cov := 1.0 - smoothstep(-0.75, 0.75, d_outer)
				if cov <= 0 {
					continue
				}

				// Calm vertical gradient: sky-cobalt (#3B82F6) to deep indigo (#1D4ED8).
				ty := clamp((fy - (half - box_half)) / (2 * box_half), 0, 1)
				br := lerp_f32(59.0, 29.0, ty)
				bg := lerp_f32(130.0, 78.0, ty)
				bb := lerp_f32(246.0, 216.0, ty)

				// Subtle top inner sheen.
				rim := (1.0 - smoothstep(-3.0, 0.0, d_outer)) * (1.0 - ty) * 0.16
				br = lerp_f32(br, 255.0, rim)
				bg = lerp_f32(bg, 255.0, rim)
				bb = lerp_f32(bb, 255.0, rim)

				// Crisp geometric emblem: layered rounded diamond + inner ring.
				// Rotate 45 degrees for a clean diamond prism.
				rx := (cx + cy) * 0.70710678
				ry := (cy - cx) * 0.70710678
				d_diamond := sdf_rounded_box(rx, ry, 34.0, 34.0, 9.0)
				d_hole := sdf_rounded_box(rx, ry, 16.0, 16.0, 5.0)
				// Ring = inside outer diamond, outside inner hole.
				d_emblem := max(d_diamond, -d_hole)
				emb_cov := 1.0 - smoothstep(-0.8, 0.8, d_emblem)

				// Small centered dot inside the diamond.
				d_dot := math.sqrt(cx * cx + cy * cy) - 7.5
				dot_cov := 1.0 - smoothstep(-0.8, 0.8, d_dot)

				fg := clamp(emb_cov + dot_cov * 0.85, 0, 1)
				pr := lerp_f32(br, 255.0, fg * 0.96)
				pg := lerp_f32(bg, 255.0, fg * 0.96)
				pb := lerp_f32(bb, 255.0, fg * 0.96)

				r_acc += pr * cov
				g_acc += pg * cov
				b_acc += pb * cov
				a_acc += cov
			}

			idx := (y * size + x) * 4
			if a_acc > 0 {
				buf[idx + 0] = u8(clamp(r_acc / a_acc, 0, 255))
				buf[idx + 1] = u8(clamp(g_acc / a_acc, 0, 255))
				buf[idx + 2] = u8(clamp(b_acc / a_acc, 0, 255))
				buf[idx + 3] = u8(clamp((a_acc / 4.0) * 255.0, 0, 255))
			}
		}
	}
	return buf
}
