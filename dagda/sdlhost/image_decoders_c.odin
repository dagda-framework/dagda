package sdlhost

import "core:c"

// Foreign bindings to Dagda's vendored C image-decoder static library
// (dagda/sdlhost/imgdec/dagda_imgdec.c, #344):
//   - simplewebp.h (WebP VP8 / VP8L / VP8X+ALPH)
//   - stb_image.h  (GIF still and animated, STBI_ONLY_GIF)
//   - nanosvg.h + nanosvgrast.h (SVG parse and CPU rasterization)
//
// Built into .tools/imgdec/<platform>/ by scripts/setup-odin.sh / .ps1 and
// scripts/odin.sh / .ps1.

when ODIN_OS == .Linux {
	foreign import dagda_imgdec {
		"../../.tools/imgdec/linux/libdagda_imgdec.a",
		"system:m",
	}
} else when ODIN_OS == .Darwin {
	foreign import dagda_imgdec {
		"../../.tools/imgdec/darwin/libdagda_imgdec.a",
	}
} else when ODIN_OS == .Windows {
	foreign import dagda_imgdec {
		"../../.tools/imgdec/windows-amd64/dagda_imgdec.lib",
	}
}

@(private = "package")
@(default_calling_convention = "c")
foreign dagda_imgdec {
	dagda_imgdec_free :: proc(ptr: rawptr) ---

	dagda_webp_decode :: proc(
		data: [^]u8,
		len: c.size_t,
		out_w: ^c.int,
		out_h: ^c.int,
	) -> [^]u8 ---

	dagda_gif_decode :: proc(
		data: [^]u8,
		len: c.size_t,
		out_w: ^c.int,
		out_h: ^c.int,
		out_frames: ^c.int,
		out_delays_ms: ^[^]c.int,
	) -> [^]u8 ---

	dagda_svg_measure :: proc(
		data: [^]u8,
		len: c.size_t,
		out_w: ^c.float,
		out_h: ^c.float,
	) -> c.int ---

	dagda_svg_rasterize :: proc(
		data: [^]u8,
		len: c.size_t,
		w: c.int,
		h: c.int,
		has_tint: c.int,
		tint_r: u8,
		tint_g: u8,
		tint_b: u8,
		tint_a: u8,
		out_rgba: [^]u8,
	) -> c.int ---
}
