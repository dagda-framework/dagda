# Dense text rendering

The [glyph atlas example](../examples/glyph-atlas/) has a scrollable list
of 2,000 distinctly numbered labels. All rows are in the driver tree.
At 640 × 400 points the first 12 rows and part of the thirteenth are
visible. The host checks the window and scroll clip before painting.
The checks include shadows, rotation, keyboard focus and text that can
extend beyond an unstyled label's box.

The font packs glyphs into shelves on 256 × 256 pages. Ordinary text uses
one coverage byte per pixel. Emoji use four straight RGBA bytes. Shaping
and advances stay in window points.

## Smooth 1× text rendering (#396)

By default, grayscale text uses three improvements over v0.18.0 so 12–15 px UI
and body text stays crisp and evenly spaced on 1× displays:

1. **Light vertical-only hinting (`FT_LOAD_TARGET_LIGHT`).** FreeType hints
   horizontal stems onto integer pixel rows while preserving horizontal design
   advances, matching `kb_text_shape` advances instead of shifting stems onto a
   conflicting full-hinted grid.
2. **Horizontal physical-pixel rounding and 4-phase subpixel positioning.**
   At 1× and fractional scales (`scale_x < 1.75`, isotropic scale, raster height
   `<= 48` px), each glyph's horizontal pen position `x * scale_x` is quantized
   to quarter-pixels (`0, 0.25, 0.5, 0.75` px) and its FreeType outline is
   translated horizontally by `phase * 16` (26.6 fixed point) before
   rasterization. At 2×+ or for larger glyphs and colour emoji, glyphs round
   horizontally in physical pixels (`floor(x * scale_x + 0.5)`) rather than
   flooring logical `x`. Vertical baseline placement stays unchanged so
   underlines, strikethroughs and mnemonic rules remain aligned.
3. **Foreground-luminance coverage curve with dark-ink stem darkening.**
   A precomputed 4-bucket tone LUT (`Dark`, `Mid_Dark`, `Mid_Light`, `Light`,
   indexed by quantized Rec. 709 foreground luminance; `gamma = 1.5`, dark-ink
   stem-darkening contrast `0.7`) is applied once when caching each grayscale
   glyph mask (including text-on-path). On light ink (`Light`), `a^(1/1.5)`
   lifts mid-tone coverage noticeably (+33/255 at 50%) so light-on-dark stems do
   not erode; on dark ink (`Dark`), stem darkening offsets the `gamma = 1.5`
   darkening so the resulting curve stays close to plain sRGB blending (within
   +7/255 in mid-tones) without washing out thin strokes. Because the curve
   lives in the cached mask, software, Metal, OpenGL and fallback SDL renderers
   stay pixel-identical with zero extra GPU read-backs and zero per-frame shader
   cost.

On the controls gallery (`DejaVuSans.ttf`, 960 × 640), resident atlas storage
remains **1 page (64 KiB)** at both 1× (81 → 205 cached glyph variants, shelf
height 48 → 102 px) and 2× (1 page, 64 KiB), well within the eight-page warm
budget.

The [smooth-text specimen](../examples/smooth-text/) renders dark-mode and
light-mode 12–15 px UI text at 1× (`AdwaitaSans-Subset.ttf`):

| Before (`--legacy` / v0.18.0) | After (default smooth 1×) |
| --- | --- |
| ![Before smooth 1x text](text-1x-before.png) | ![After smooth 1x text](text-1x-after.png) |

### Opting out

To restore v0.18.0 full-hinted, logical-`x`-floored, unadjusted sRGB text
rendering (byte-identical to v0.18.0):

- Set `App.disable_smooth_text = true` in code (and `Render_Png_Tables.disable_smooth_text = true` for standalone `render_png` calls; `render_png` invoked from a live window also inherits the live `App.disable_smooth_text`), or
- Set `DAGDA_LEGACY_TEXT=1` (also accepts `true`, `yes`, `on`) in the
  environment.

### Horizontal LCD text at 1× (#413)

Set `App.text_aa = .Auto` to use a display's reported horizontal stripe
order. Try `examples/smooth-text` with `--lcd` in a live window. On X11 the
host reads the active XRandR output. On Wayland it reads the compositor's
`wl_output.geometry` and matches a unique version-4 output description to
the SDL display. Windows reads the monitor’s configured ClearType
`PixelStructure` and checks its current device orientation. Vertical stripes, rotated or reflected outputs, ambiguous
matches and missing information all select grayscale.

For a known panel, `.RGB` or `.BGR` supplies the order for the window's
initial display. Moving to another display disables that override. The
environment variable `DAGDA_TEXT_AA=grayscale|auto|rgb|bgr` overrides the
app setting. Grayscale is the default. Automatic discovery on macOS
currently returns grayscale. An explicit order requires a known,
unrotated display orientation.

LCD uses FreeType's horizontal LCD raster with three coverage samples per
pixel. The grayscale tone curve applies to each sample. RGB and BGR share
the same three-channel atlas pages and exchange red and blue at blend time.
Shaped and unshaped text keep their existing advances. Runs that contain
LCD text or emoji composite against their visible background in painter
order, using one renderer read-back and an opaque copy of the result.
If the renderer cannot read and replace those pixels, the host retries
ordinary text with grayscale coverage.

At a scale of 1.75 or higher, with unequal horizontal and vertical scales,
or in legacy mode, text uses its usual raster. Colour emoji retain their
intrinsic colours. Rotated labels use grayscale. Public captures (including
driver crops, `--snap`, `--final-frame` and `render_png`) and the dummy and
offscreen video drivers always use grayscale for ordinary text. A driver
capture of a live LCD window restores its on-screen rendering before
presentation.

The font keeps eight warm atlas pages. It recycles the least recently used
page outside the current frame when a shelf fills. If all pages are in use,
the working set grows. The host trims unused surplus pages after drawing.
Each cached glyph records its page generation.
Visible glyphs repopulate evicted pages from their cached bitmap. Ordinary
text submits coverage quads in painter order across colour and background
changes. On Apple-family GPUs with an 8-bit unorm target, Metal reads the destination attachment in tile memory. Desktop
OpenGL copies disjoint groups within GPU memory. Their fragment programs
reproduce the integer blend of SDL's software texture blitter. Other Metal
devices and unsupported drawable formats use SDL geometry blending. A mixed run
containing colour emoji takes one CPU read-back of its visible rectangle.

## Frame-time benchmark

Build once, then run each workload on a Mac with a 2× display.

```sh
mkdir -p build
./scripts/odin.sh build examples/glyph-atlas -collection:dagda=. -o:speed -out:build/atlas
export SDL_VIDEODRIVER=cocoa SDL_RENDER_DRIVER=metal DAGDA_SDL_HIGH_PIXEL_DENSITY=1
export DAGDA_FONT="$PWD/tests/fonts/dejavu/DejaVuSans.ttf" DAGDA_FONT_SYSTEM=0
build/atlas --bench
build/atlas --bench --emoji
build/atlas --bench --cjk
./scripts/odin.sh build examples/controls-gallery -collection:dagda=. -o:speed -out:build/gallery
build/gallery --bench
```

Each invocation warms up for five frames and prints 30 samples in
microseconds, from the canvas builder through frame resolution, drawing
and SDL presentation. The 200-emoji case is a single line over the canvas
without a label fill. Use the tree from a standalone `--final-frame` run
with the same environment to check the actual window and backing sizes.

The gallery benchmark opens the File menu over a focused name field on
the bevelled skin, with styled labels and gradient fills. Use
`SDL_RENDER_DRIVER=software` for the software matrix. Compile the list
with `-define:DAGDA_ATLAS_ROWS=10000` to measure a larger non-virtual
column. The reference target for the 2,000-row list and the emoji line is
a warm median and p95 below 16.7 ms on Apple M4. CI checks rendering and
read-backs independently of machine speed.

Eight warm CPU pages occupy up to 2 MiB. Each additional visible RGBA
page occupies 256 KiB. Each alpha page occupies 64 KiB. Metal and desktop OpenGL also
use single-channel mask textures. The portable SDL texture path expands
a mask to RGBA for upload. Oversized glyphs use clipped 256 × 256 scratch
tiles. The font's source bitmap cache and the colour-run upload are
separate from the page budget.

## Reference measurements

Apple M4 with SDL 3.4.20 on Cocoa, against framework sources from
`351372b`. The table gives 30 warm frame times. The read counter
interposed SDL_RenderReadPixels for the entire process. The mixed
gallery's two reads were also present on main. A build with
`-define:DAGDA_ATLAS_TRACE=true` prints the glyph-specific count
and number of alpha quads after each frame.

| Scene | Renderer | Density | Median ms, before → after | p95 ms, before → after | Reads/frame, before → after |
| --- | --- | ---: | ---: | ---: | ---: |
| 2,000 labels | Metal | 1× | 33.84 → 8.08 | 51.91 → 9.58 | 0 → 0 |
| 2,000 labels | Metal | 2× | 35.64 → 8.21 | 53.39 → 9.65 | 0 → 0 |
| 2,000 labels | Software | 1× | 15.37 → 8.19 | 15.46 → 9.39 | 0 → 0 |
| 2,000 labels | Software | 2× | 36.77 → 8.51 | 37.56 → 9.18 | 0 → 0 |
| 200 emoji | Metal | 1× | 62.31 → 8.20 | 256.00 → 9.52 | 200 → 1 |
| 200 emoji | Metal | 2× | 58.31 → 8.38 | 62.18 → 9.63 | 200 → 1 |
| 200 emoji | Software | 1× | 8.68 → 8.28 | 17.39 → 10.23 | 200 → 1 |
| 200 emoji | Software | 2× | 7.90 → 7.94 | 9.89 → 9.52 | 200 → 1 |
| Mixed gallery | Metal | 1× | 8.45 → 8.09 | 9.24 → 9.48 | 2 → 2 |
| Mixed gallery | Metal | 2× | 8.59 → 8.55 | 9.66 → 9.63 | 2 → 2 |
| Mixed gallery | Software | 1× | 8.32 → 8.45 | 8.68 → 8.85 | 2 → 2 |
| Mixed gallery | Software | 2× | 8.20 → 8.05 | 9.26 → 9.39 | 2 → 2 |
| 10,000 labels | Metal | 1× | 208.09 → 49.20 | 283.51 → 63.55 | 0 → 0 |

The CJK comparison below uses the eight-page implementation in `74ea198`
as its baseline. The CJK benchmark used Hiragino Sans GB as the primary font. It painted all 640 distinct glyphs on an 800 × 640 point canvas. On the first 2× frame the reviewed implementation created 26 pages and evicted 18. It then replaced 25 pages on every measured frame. The new implementation created 26 alpha pages on the first frame (1.625 MiB of CPU atlas pixels) and kept them throughout measurement. Both versions made zero renderer reads. The measured wall times include presentation. Removing the churn produced little change in those frame times.

| Renderer | Density | Warm resident pages, before → after | Creates and evictions per warm frame, before → after | Median ms, before → after | p95 ms, before → after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Metal | 1× | 7 → 7 | 0/0 → 0/0 | 8.19 → 8.47 | 9.24 → 9.46 |
| Metal | 2× | 8 → 26 | 25/25 → 0/0 | 8.22 → 8.34 | 9.44 → 9.40 |
| Software | 1× | 7 → 7 | 0/0 → 0/0 | 8.40 → 8.20 | 9.15 → 9.53 |
| Software | 2× | 8 → 26 | 25/25 → 0/0 | 8.34 → 8.23 | 9.11 → 9.04 |
