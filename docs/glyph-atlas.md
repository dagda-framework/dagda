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

The font keeps eight atlas pages and recycles the least recently used page
when a new shelf cannot fit. Each cached glyph records its page generation.
Visible glyphs repopulate evicted pages from their cached bitmap. Ordinary
text submits coverage quads in painter order across colour and background
changes. Metal reads the destination attachment in tile memory. Desktop
OpenGL copies disjoint groups within GPU memory. Their fragment programs
reproduce the integer blend of SDL's software texture blitter. A mixed run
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

The resident CPU page budget is at most 2 MiB (eight 256 × 256 RGBA
pages). An alpha page occupies 64 KiB. Metal and desktop OpenGL also
use single-channel mask textures. The portable SDL texture path expands
a mask to RGBA for upload. Oversized glyphs use clipped 256 × 256 scratch
tiles. The font's source bitmap cache and the colour-run upload are
separate from the page budget.
