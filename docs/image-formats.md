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
    {id = SPINNER,  format = .APNG, bytes = spinner_apng}, // .PNG also detects APNG acTL
    {id = ICON,     format = .SVG,  bytes = icon_svg},
}
```

## Formats

- **WebP (`.WebP`)** — still (lossy VP8, lossless VP8L, extended VP8X with
  alpha) and animated (`VP8X` + `ANIM` + `ANMF` chunks with alpha blending and
  background disposal).
- **GIF (`.GIF`)** — still and animated GIF87a / GIF89a with LZW, interlacing,
  transparency, all four disposal modes, per-frame delays, and `NETSCAPE2.0` /
  `ANIMEXTS1.0` loop counts.
- **APNG (`.APNG`, or `.PNG` with an `acTL` chunk)** — animated PNG with
  `acTL`/`fcTL`/`fdAT` chunks, `NONE`/`BACKGROUND`/`PREVIOUS` disposal and
  `SOURCE`/`OVER` blending, decoded on top of `core:image/png`. Static PNGs
  without `acTL` take the unchanged static PNG path.
- **SVG icons (`.SVG`)** — rasterized on the CPU at the element's exact device
  pixel size and display density (`1x`, `2x`, canvas zoom), cached per
  `(width_px, height_px, tint)` under `App.image_cache_max_bytes`, and drawn
  through the CPU image-fill / image-surface path so software and GPU renderers
  paint identical pixels.

Every format supports `async = true`, `placeholder`, `max_width` /
`max_height`, `sampling = .Smooth`, `App.on_image`, and
`App.image_cache_max_bytes`.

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

## Animation playback and deterministic testing

- **Host clock:** animated WebP, GIF and APNG advance on the host clock
  (`host_clock_now`). A zero frame delay is normalized to 100 ms.
- **Offscreen pause:** an animated image not painted with a non-empty clip in
  the latest frame (or while the window is hidden or minimized) pauses and
  preserves its frame and phase until it returns onscreen.
- **Reduced motion:** when reduced motion is active (`--reduced-motion`,
  `DAGDA_REDUCED_MOTION=1`, `App.reduced_motion = .On`, or system preference),
  every animated image pauses on frame 0.
- **Zero idle overhead:** apps without animated images do no per-frame
  animation work, and animating apps never wake `SDL_WaitEventTimeout` faster
  than the soonest visible frame delay requires.
- **Driven clock (`--clock driven` or `--driven-clock`):** host time starts at
  `0 ms` and advances only on `clock +<ms>` (`clock-advance`). Captures at
  fixed driven timestamps are byte-identical across runs. Infinite-loop
  animations do not block `clock settle`.

## Vendored decoders

Decoder C sources live in `dagda/sdlhost/imgdec/` with pinned commits,
SHA-256 checksums (`SOURCES.json`, verified by `verify_sources.py`), and
licence notices in `LICENSES/`:

- `simplewebp.h` (BSD-3-Clause + WebM patent grant) — WebP VP8/VP8L/ALPH.
- `stb_image.h` compiled with `STBI_ONLY_GIF` (MIT / Unlicense) — GIF.
- `nanosvg.h` + `nanosvgrast.h` (Zlib) — SVG parse and CPU rasterization.

`scripts/setup-odin.sh` / `scripts/setup-odin.ps1` and `scripts/odin.sh` /
`scripts/odin.ps1` build the static archive automatically into
`.tools/imgdec/<platform>/` on Linux, macOS and Windows.

## Example and tests

- `examples/image-formats` renders all formats at 1x and 2x, monochrome SVG
  tinting on `.Image` and `Surface`, async WebP, and an offscreen toggle.
- `examples/image-formats/tests/e2e_image_formats.py` checks 1x/2x software
  pixels, 2x SVG sharpness, exact Metal/OpenGL parity, byte-identical
  `--clock driven` animation frames, offscreen pause/resume, and
  `--reduced-motion` first-frame lock.
- `dagda/sdlhost/image_formats_test.odin` unit-tests every decoder, cache
  accounting, offscreen pause, reduced motion, idle wait budgeting, and
  `--clock driven`.
