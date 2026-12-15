# Dirty-region partial repaints

Dagda caches each window's last painted frame in a persistent SDL render-target
texture and repaints only the regions whose visual inputs changed (#363). When
only a caret blinks, a button hovers, or a spinner advances in a dense HiDPI
window, unchanged tiles are reused without re-rasterizing their elements,
glyphs, shadows, or surfaces.

## How it works

1. **64 × 64 device-pixel tile grid.** The window's physical output size is
   divided into fixed 64 × 64 pixel tiles (32 × 32 logical points at 2×).
2. **Conservative per-tile hashing.** Before painting each frame, the host
   computes a global hash (output size, viewport, render scale, canvas and zoom
   transforms, palette, appearance, chrome surfaces, editing colors, and loaded
   fonts) and scatters a per-element hash in painter order into every tile
   intersected by each visible element's conservative painted pixel bounds
   (including shadows, rotation, focus rings, thick strokes, pressed button
   offsets, and overflowing unstyled label text), followed by all window
   overlays (scrollbars, menu bar, open menus and submenus, popovers,
   dropdowns, color pickers, spelling menus, tooltips, KeyTips, command
   palette, and inspector). Offscreen elements outside the window or scroll
   clip are skipped in O(1), matching `paint_cull.odin`.
3. **Disjoint merged dirty rectangles.** Adjacent dirty tiles are greedily
   merged into pairwise-disjoint rectangles whose union is the exact set of
   dirty tiles clipped to the window. Disjoint changed areas (such as a
   blinking caret at top-left and a spinner at top-right) remain separate small
   rectangles rather than merging into one large bounding box.
4. **Shared glyph atlas lifetime.** `Glyph_Atlas.in_frame` spans the entire
   frame across all dirty rectangles, so a later rectangle never evicts or
   recycles an atlas page referenced by quads submitted earlier in the same
   frame (#345).
5. **Clip-invariant primitives.** Exact read-back blends (gradients, surfaces,
   shadows, colour emoji) and programmable-blending Metal glyph quads
   (`BGRA8Unorm` / `RGBA8Unorm`) operate on the persistent target identically
   under a tile clip. Diagonal 1-pixel `SDL_RenderLine` icons (dropdown
   chevrons, menu check marks, submenu arrows, spelling squiggles) that cross a
   dirty-rect edge on the persistent target are rasterized unclipped into a
   reused integer-aligned scratch target before blitting clipped, eliminating
   SDL software Bresenham clip-boundary seams. Offscreen label targets
   (rotation and group opacity) draw directly in texture-local coordinates.

## Full repaint triggers

The host falls back to a single unclipped full-window repaint on:

- the first frame (or whenever the persistent render target is created),
- window resize, viewport change, or display density / scale change,
- palette, resolved host chrome, system appearance, canvas transform, or font
  change,
- render target or device reset (`SDL_EVENT_RENDER_TARGETS_RESET`,
  `SDL_EVENT_RENDER_DEVICE_RESET`, `SDL_EVENT_RENDER_DEVICE_LOST`),
- dirty area exceeding **50% of total tiles** (above 50%, repeated per-rect
  element-loop traversal and clip changes cost as much as one full-window pass,
  and fragmented dirty patterns can visit overlapping elements multiple times),
- the CPU `software` renderer by default (see [Software renderer](#software-renderer)),
- explicit opt-out (see below).

## Software renderer

Hardware GPU renderers (`metal`, `opengl`, `vulkan`, `direct3d*`) keep dirty-region
partial repaints enabled by default. On SDL's CPU `software` renderer, SDL3 does
not guarantee that the window surface survives `SDL_RenderPresent` (for example,
double-buffered Wayland `wl_shm` swapchains), so preserving a persistent
render-target texture requires blitting the entire window backbuffer on the CPU
every frame. For sparse and medium windows that full-window CPU copy costs more
than painting directly into the window surface, so the `software` renderer
defaults to direct full repaints.

Enabling verification mode (`-define:DAGDA_DAMAGE_CHECK=true` or
`DAGDA_DAMAGE_CHECK=1`) activates dirty-region partial repaints and
pixel-for-pixel checking on the `software` renderer as well (unless the app
opted out or `DAGDA_FULL_REPAINT=1` is set), so headless CI and unit tests
continue to verify partial repaint correctness without a GPU.

## Opt-out

Apps and users can force full repaints at any time:

- **In code:** set `App.disable_dirty_regions = true` (appended at the end of
  `sdlhost.App`; defaults to `false`). When set, the host draws directly to the
  window swapchain with no persistent render target and no tile hashing. The
  app's opt-out always wins.
- **In the environment:** set `DAGDA_FULL_REPAINT=1` (accepts `1`, `true`,
  `yes`, `on`, case-insensitive) to force full repaints. The environment
  variable can only force full repaints; setting `DAGDA_FULL_REPAINT=0` never
  re-enables dirty regions when `App.disable_dirty_regions = true`.

## Verification mode (`DAGDA_DAMAGE_CHECK`)

To prove that partial repaints never miss a pixel, build with
`-define:DAGDA_DAMAGE_CHECK=true` or set `DAGDA_DAMAGE_CHECK=1` in the
environment. On every partial repaint, the host also renders a full reference
frame into a second render target and compares both frames pixel for pixel. Any
mismatch prints the frame serial, tile coordinates, pixel coordinates,
offending element ID/role, and RGBA values to `stderr`, and exits non-zero.

## Driver telemetry (`perf`)

The existing `perf` driver operation reports dirty-region metrics on every
frame record alongside its timings:

- `"damage_full"`: `true` if a full repaint ran, `false` for a partial repaint.
- `"dirty_tiles"` / `"total_tiles"`: repainted tiles out of the grid total.
- `"repainted_pixels"` / `"total_pixels"`: exact device pixels repainted.

## Animated image hook (#344)

`Cached_Image` exposes a `frame_revision: u64` field hashed into every tile
referencing that image ID (for `.Image` elements, tiled/nine-slice graphic
fills, surface images, and inline text images). Animated image decoders simply
increment `Cached_Image.frame_revision` whenever a frame advances to invalidate
only the tiles overlapping that image.

## Example and benchmark

See [examples/dirty-regions/main.odin](../examples/dirty-regions/main.odin) and
[examples/dirty-regions/tests/e2e_dirty_regions.py](../examples/dirty-regions/tests/e2e_dirty_regions.py):

```sh
./scripts/odin.sh build examples/dirty-regions -collection:dagda=. -o:speed -out:build/dirty-regions
./build/dirty-regions --bench           # dirty-tile partial repaints
./build/dirty-regions --bench --full    # forced full repaints
```
