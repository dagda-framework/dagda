package sdlhost

import "core:c"

// Foreign bindings to Dagda's vendored C image-decoder static library
// (dagda/sdlhost/imgdec/dagda_imgdec.c, #344):
//   - simplewebp.h (WebP VP8 / VP8L / VP8X+ALPH)
//   - stb_image.h  (GIF still and animated, STBI_ONLY_GIF, STBI_MAX_DIMENSIONS=16384)
//   - nanosvg.h + nanosvgrast.h (SVG parse and CPU rasterization)
//
// Built into .tools/imgdec/<platform>/ by scripts/setup-odin.sh / .ps1 and
// scripts/odin.sh / .ps1 (rebuilt automatically when C sources change via
// SHA-256 stamp).

// The pinned compiler wrappers identify type checks, which do not link.
@(private = "file")
IMGDEC_CHECK_ONLY :: #config(DAGDA_CHECK_ONLY, false)

when ODIN_OS == .Linux {
	@(private = "file")
	IMGDEC_LIB_PATH :: "../../.tools/imgdec/linux/libdagda_imgdec.a"
	when !IMGDEC_CHECK_ONLY && !#exists(IMGDEC_LIB_PATH) {
		#panic("Could not find the compiled dagda_imgdec library at \"" + IMGDEC_LIB_PATH + "\"; build it by running `bash dagda/sdlhost/imgdec/build_unix.sh` (or `bash scripts/setup-odin.sh`).")
	}
	foreign import dagda_imgdec {
		IMGDEC_LIB_PATH,
		"system:m",
	}
} else when ODIN_OS == .Darwin {
	@(private = "file")
	IMGDEC_LIB_PATH :: "../../.tools/imgdec/darwin/libdagda_imgdec.a"
	when !IMGDEC_CHECK_ONLY && !#exists(IMGDEC_LIB_PATH) {
		#panic("Could not find the compiled dagda_imgdec library at \"" + IMGDEC_LIB_PATH + "\"; build it by running `bash dagda/sdlhost/imgdec/build_unix.sh` (or `bash scripts/setup-odin.sh`).")
	}
	foreign import dagda_imgdec {
		IMGDEC_LIB_PATH,
	}
} else when ODIN_OS == .Windows {
	@(private = "file")
	IMGDEC_LIB_PATH :: "../../.tools/imgdec/windows-amd64/dagda_imgdec.lib"
	when !IMGDEC_CHECK_ONLY && !#exists(IMGDEC_LIB_PATH) {
		#panic("Could not find the compiled dagda_imgdec library at \"" + IMGDEC_LIB_PATH + "\"; build it by running `pwsh -File dagda/sdlhost/imgdec/build_windows.ps1` (or `pwsh -File scripts/setup-odin.ps1`).")
	}
	foreign import dagda_imgdec {
		IMGDEC_LIB_PATH,
	}
}

@(private = "package")
@(default_calling_convention = "c")
foreign dagda_imgdec {
	dagda_imgdec_free :: proc(ptr: rawptr) ---

	dagda_webp_decode :: proc(
		data: [^]u8,
		len: c.size_t,
		max_pixels: c.size_t,
		out_w: ^c.int,
		out_h: ^c.int,
	) -> [^]u8 ---

	dagda_gif_decode :: proc(
		data: [^]u8,
		len: c.size_t,
		max_pixels: c.size_t,
		max_total_bytes: c.size_t,
		out_w: ^c.int,
		out_h: ^c.int,
		out_frames: ^c.int,
		out_delays_ms: ^[^]c.int,
	) -> [^]u8 ---

	dagda_svg_parse :: proc(
		data: [^]u8,
		len: c.size_t,
		out_w: ^c.float,
		out_h: ^c.float,
		out_bytes: ^c.size_t,
	) -> rawptr ---

	dagda_svg_free :: proc(svg_handle: rawptr) ---

	dagda_svg_rasterize_parsed :: proc(
		svg_handle: rawptr,
		w: c.int,
		h: c.int,
		max_pixels: c.size_t,
		has_tint: c.int,
		tint_r: u8,
		tint_g: u8,
		tint_b: u8,
		tint_a: u8,
		out_rgba: [^]u8,
	) -> c.int ---
}
