# WebP, animated GIF and APNG, and SVG icons (#344)

Apps can load still and animated WebP, still and animated GIF, animated PNG
(APNG), and SVG icons through the same `sdlhost.Image_Source` table and
decoded-image cache used by PNG, JPEG and smooth images
([smooth-images.md](smooth-images.md)).

```odin
images = {
    {id = PHOTO,    format = .WebP, bytes = photo_webp, sampling = .Smooth, async = true},
    {id = STICKER,  format = .WebP, bytes = anim_webp},
    {id = REACTION, format = .GIF,  bytes = reaction_gif},
    {id = SPINNER,  format = .APNG, bytes = spinner_apng}, // opt-in; .PNG stays static
    {id = ICON,     format = .SVG,  bytes = icon_svg},
}
```

## Formats

- **WebP (`.WebP`)** — still (lossy VP8, lossless VP8L, extended VP8X with
  alpha) and animated (`VP8X` + `ANIM` + `ANMF` chunks with alpha blending and
  background disposal).
- **GIF (`.GIF`)** — still and animated GIF87a / GIF89a with LZW, interlacing,
  transparency, all four disposal modes (matching browsers: disposal 2 clears to
  transparent RGBA even when no transparent palette index is set), per-frame
  delays, and `NETSCAPE2.0` / `ANIMEXTS1.0` loop counts.
- **APNG (`.APNG`)** — opt-in animated PNG with `acTL`/`fcTL`/`fdAT` chunks,
  `NONE`/`BACKGROUND`/`PREVIOUS` disposal and `SOURCE`/`OVER` blending, decoded
  on top of `core:image/png`. Static PNGs passed with `.APNG` decode cleanly as
  single frames; `format = .PNG` stays strictly static so existing `.PNG`
  callers never animate unexpectedly.
- **SVG icons (`.SVG`)** — parsed and sanitized once into a cached read-only
  `NSVGimage`, rasterized on the `#343` worker pool (never blocking the host
  thread) at the element's exact device pixel size and display density (`1x`,
  `2x`, canvas zoom), cached per `(width_px, height_px, tint)`, pruned after 2
  unused frames, and accounted under `App.image_cache_max_bytes`. A raster drawn
  or received from a worker this frame stays resident even if it exceeds the cap. Drawn through
  the CPU image-fill / image-surface path so software and GPU renderers paint
  identical pixels.

Every format supports `async = true`, `placeholder`, `max_width` /
`max_height`, `sampling = .Smooth`, `App.on_image`, `App.image_max_pixels`, and
`App.image_cache_max_bytes`.

## Decode safety limits and pixel budget

Because chat and document apps decode untrusted images from external sources,
every format enforces header-checked limits **before** allocating pixel buffers:

- **Per-image pixel budget (`App.image_max_pixels`):** defaults to
  `IMAGE_DEFAULT_MAX_PIXELS` (64 megapixels; `16384` hard per-axis dimension
  cap), checked from the header before allocating across RGBA, PNG, JPEG, WebP,
  GIF, APNG, and SVG. Set `App.image_max_pixels` to adjust it (negative lifts
  the pixel cap up to `16384 x 16384`).
- **Animation frame and byte caps:** animated GIF, WebP, and APNG pre-scan frame
  headers and reject animations exceeding `IMAGE_ANIM_MAX_FRAMES` (4096 frames)
  or `IMAGE_ANIM_MAX_DECODE_BYTES` (256 MiB, including frames, working canvas,
  previous-frame buffer, sub-decode buffers, and smooth mips).
- **SVG sanitization:** non-finite geometry/style attributes are rejected,
  extreme stroke widths and dash arrays are clamped to sane multiples of the
  image size, and round-cap/join curve divisions and dash subdivisions are
  bounded in the rasterizer.

## Monochrome SVG colour overrides

Set a colour override on the asset (`Image_Source.tint`) or per element
(`Graphic.image_tint`, `dagda.Surface_Image.tint`):

```odin
graphics = {
    {id = ID_PRIMARY, image_id = ICON, image_fit = .Fit, image_tint = {28, 108, 224, 255}},
    {id = ID_DANGER,  image_id = ICON, image_fit = .Fit, image_tint = {216, 48, 64, 255}},
}
```

Zero alpha leaves the SVG's own colours intact. A non-zero alpha overrides
every non-`none` fill and stroke (including `fill="currentColor"`) while
preserving `fill="none"` / `stroke="none"` and shape opacities.

## Bundled vector icons (`dagda/icons`)

`dagda/icons` bundles 71 uniform 24×24 stroke icons (derived from Lucide ISC
and Feather MIT; see `LICENSES/Lucide-Feather-ISC-MIT.txt`) in a pure Odin
package (~13 KiB total). Look up icons by enum (`icons.Icon.Save`) or name
(`icons.by_name("save")`), and pass `icons.image_id(ic)` to `Graphic.image_id`,
`Button_Style.icon_image_id`, `App.menu_icons`, or the `controls.icon`,
`controls.icon_button`, and `controls.toolbar_icon_button` helpers. `sdlhost`
resolves bundled icon IDs automatically without `App.images` boilerplate,
rasterizes UI sizes (`<= 256 px`) synchronously for frame-1 clarity, and
settles larger hero sizes during headless `--snap` runs.

## Animation playback and deterministic testing

- **Host clock & browser-style delay clamping:** animated WebP, GIF and APNG
  advance on the host clock (`host_clock_now`). Across all three formats, frame
  delays `<= 10 ms` (including `0 ms`) normalize to `100 ms`, and delays in
  `11..15 ms` clamp to `16 ms`, matching browsers so hostile 1 ms animations
  never pin a CPU core.
- **Offscreen pause:** an animated image not painted with a non-empty clip in
  the latest frame (or while the window is hidden or minimized) pauses and
  preserves its frame and phase until it returns onscreen.
- **Reduced motion:** when reduced motion is active (`--reduced-motion`,
  `DAGDA_REDUCED_MOTION=1`, `App.reduced_motion = .On`, or system preference),
  every animated image pauses on frame 0.
- **Zero idle overhead:** apps without animated images do no per-frame
  animation work, and animating apps never wake `SDL_WaitEventTimeout` faster
  than the soonest visible frame delay requires (never faster than 16 ms).
- **Driven clock (`--clock driven` or `--driven-clock`):** host time starts at
  `0 ms` and advances only on `clock +<ms>` (`clock-advance`). Captures at
  fixed driven timestamps are byte-identical across runs. Infinite-loop
  animations do not block `clock settle`.

## Vendored decoders

Decoder C sources live in `dagda/sdlhost/imgdec/` with pinned commits,
SHA-256 checksums, recorded local patches (`SOURCES.json`, verified by
`verify_sources.py`), and licence notices in `LICENSES/`:

- `simplewebp.h` (BSD-3-Clause + WebM patent grant) — WebP VP8/VP8L/ALPH.
- `stb_image.h` compiled with `STBI_ONLY_GIF` and `STBI_MAX_DIMENSIONS=16384`
  (MIT / Unlicense, patched for browser-matching transparent GIF disposal 2) — GIF.
- `nanosvg.h` + `nanosvgrast.h` (Zlib, patched to bound curve divisions, dash
  subdivisions, and fixed-point scanline coordinates) — SVG parse and CPU rasterization.

`scripts/setup-odin.sh` / `scripts/setup-odin.ps1` and `scripts/odin.sh` /
`scripts/odin.ps1` build the static archive automatically into
`.tools/imgdec/<platform>/` (universal `arm64` + `x86_64` on macOS, native on
Linux and Windows via MSVC / `vswhere`) and rebuild automatically via a SHA-256
stamp whenever any C source changes. The wrappers skip the archive build for
`check`, including cross-target checks. Building with a bare `odin` binary without
first running the build script fails at compile time with an actionable `#panic`
naming the build script.

## Example and tests

- `examples/image-formats` renders all formats at 1x and 2x, 4-frame animated
  WebP/GIF/APNG exercising partial sub-frames, disposal modes and transparency,
  monochrome SVG tinting on `.Image` and `Surface`, async WebP, and an offscreen
  toggle.
- `examples/image-formats/tests/e2e_image_formats.py` checks 1x/2x software
  pixels, 2x SVG sharpness, exact Metal/OpenGL parity, byte-identical
  `--clock driven` animation frames (including partial frames, disposal and
  transparency), offscreen pause/resume, and `--reduced-motion` first-frame lock.
- `dagda/sdlhost/image_formats_test.odin` unit-tests every decoder, hostile
  input fixtures under `dagda/sdlhost/testdata/hostile/`, shared pixel budget,
  browser delay clamping, GIF disposal 2/3 & transparency, async SVG worker
  rasterization, SVG variant pruning & cache cap, offscreen pause, reduced
  motion, idle wait budgeting, and `--clock driven`.
