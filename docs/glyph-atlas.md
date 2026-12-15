# Dense text rendering

The [glyph atlas example](../examples/glyph-atlas/) has a scrollable list
of 2,000 distinctly numbered labels. All rows are in the driver tree.
At 640 × 400 points the first 12 rows and part of the thirteenth are
visible. The host checks the window and scroll clip before painting.
The checks include shadows, rotation, keyboard focus and text that can
extend beyond an unstyled label's box.

The font packs glyphs into shelves on 256 × 256 pages. Ordinary text uses
one coverage byte per pixel. Emoji use four straight RGBA bytes. Shaping
and advances stay in window points. The painter places glyphs on integer
output pixels and uses nearest sampling.

The font keeps eight warm atlas pages. It recycles the least recently used
page outside the current frame when a shelf fills. If all pages are in use,
the working set grows. The host trims unused surplus pages after drawing. Each cached glyph records its page generation.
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
| 2,000 labels | Metal | 1× | 33.51 → 8.31 | 34.35 → 9.45 | 0 → 0 |
| 2,000 labels | Metal | 2× | 33.46 → 8.16 | 34.44 → 9.42 | 0 → 0 |
| 2,000 labels | Software | 1× | 15.45 → 8.29 | 16.74 → 9.30 | 0 → 0 |
| 2,000 labels | Software | 2× | 37.15 → 8.51 | 37.72 → 9.44 | 0 → 0 |
| 200 emoji | Metal | 1× | 61.09 → 8.43 | 61.91 → 12.33 | 200 → 1 |
| 200 emoji | Metal | 2× | 43.02 → 8.18 | 52.38 → 11.93 | 200 → 1 |
| 200 emoji | Software | 1× | 7.94 → 7.84 | 9.41 → 9.37 | 200 → 1 |
| 200 emoji | Software | 2× | 8.29 → 8.07 | 8.60 → 9.55 | 200 → 1 |
| Mixed gallery | Metal | 1× | 8.43 → 8.42 | 12.48 → 12.07 | 2 → 2 |
| Mixed gallery | Metal | 2× | 8.53 → 8.41 | 12.22 → 13.07 | 2 → 2 |
| Mixed gallery | Software | 1× | 8.45 → 8.63 | 9.37 → 9.16 | 2 → 2 |
| Mixed gallery | Software | 2× | 7.91 → 8.19 | 9.34 → 9.35 | 2 → 2 |
