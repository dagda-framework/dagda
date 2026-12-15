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

On a known opaque label fill, a coverage page can supply preblended glyph
quads in a single geometry submission. Overlapping glyphs, mixed pages,
and intrinsic colours can share one CPU-composited run. The host reads
the visible run's backdrop once when needed, composites in paint order,
and submits one texture copy. Both renderers use the same channel rounding.

## Frame-time benchmark

Build once, then run each workload on a Mac with a 2× display.

```sh
mkdir -p build
./scripts/odin.sh build examples/glyph-atlas -collection:dagda=. -o:speed -out:build/atlas
export SDL_VIDEODRIVER=cocoa SDL_RENDER_DRIVER=metal DAGDA_SDL_HIGH_PIXEL_DENSITY=1
export DAGDA_FONT="$PWD/tests/fonts/dejavu/DejaVuSans.ttf" DAGDA_FONT_SYSTEM=0
build/atlas --bench
build/atlas --bench --emoji
```

Each invocation warms up for five frames and prints 30 samples in
microseconds, from the canvas builder through frame resolution, drawing
and SDL presentation. The 200-emoji case is a single line over the canvas
without a label fill. Use the tree from a standalone `--final-frame` run
with the same environment to check the actual window and backing sizes.

The targets on the reference Apple M4 are a warm median and p95 below
16.7 ms for each workload. Benchmarks use wall time and have no CI timing
threshold. The list had a 1280 × 800 backing buffer. Cocoa fit the emoji
canvas into a 1470 × 64-point window with 2940 × 128 output pixels.

| Metal workload at 2× | ecd38f2 median | Atlas median | ecd38f2 p95 | Atlas p95 |
| --- | ---: | ---: | ---: | ---: |
| 2,000 text rows | 33.05 ms | 8.82 ms | 35.27 ms | 10.28 ms |
| 200 colour emoji | 61.71 ms | 8.41 ms | 62.64 ms | 9.12 ms |
