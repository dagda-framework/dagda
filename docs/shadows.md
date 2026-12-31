# Drop shadows (#310)

A canvas rectangle, ellipse, path or image can cast a soft drop shadow, and
host popups (menus, submenus, dropdown lists, the colour picker, the
spelling menu, the command palette and tooltips) can cast one from the
palette. A raised panel, a dragged card or an open menu then looks lifted
off what is beneath it.

![examples/shadows: a soft shadow under a rounded card, a hard shadow, an ellipse, a rotated arrow and an open menu](shadows.png)

## A shadow

```odin
dagda.Shadow :: struct {
	offset: Point, // x right, y down; not rotated with the element
	blur:   f32,   // blur radius (>= 0); 0 paints a hard-edged shadow
	spread: f32,   // grows (> 0) or shrinks (< 0) the shape before blurring
	color:  Color, // straight alpha; alpha 0 means no shadow
}
```

The shadow is the element's shape grown by `spread`, moved by `offset`,
blurred by `blur` and painted in `color`. The blur approximates a Gaussian
with sigma = `blur` / 2, as CSS `box-shadow` does, and reaches about 1.5 ×
`blur` beyond the grown shape. A colour with alpha 0 (the zero value) means
no shadow.

## Canvas graphics

`sdlhost.Graphic` has a last field, `shadow`. Its lengths are canvas units,
like `corner_radius`, so they scale with the fitted canvas and its zoom:

```odin
graphics = {
	{id = CARD_ID, fill = {255, 255, 255, 255}, corner_radius = 18,
	 shadow = {offset = {0, 8}, blur = 20, color = {16, 24, 40, 90}}},
	{id = HARD_ID, fill = {250, 214, 90, 255},
	 shadow = {offset = {10, 10}, color = {40, 48, 70, 255}}},
}
```

- It is painted just before the element, so it lies over what was painted
  earlier and under the element itself.
- It follows the shape: a rounded rectangle's corners, an ellipse
  (including one whose `corner_radius` caps it), a closed path, or an
  image's bounds. On a rounded rectangle `spread` grows the corner radius
  with it, as CSS does; a sharp rectangle stays sharp. On a path the shape
  is dilated by `spread` with round joins.
- It turns with the element's rotation (`App.rotations`). The offset is in
  window directions, not rotated, so a light from above stays above.
- It is scaled by the element's opacity, including transitions.
- Lines, frames, handles and labels take no `Graphic.shadow`. A button
  takes its shadow from the active `Surface` (#312). On a rectangle,
  ellipse or path, a set `Surface.shadow` replaces `Graphic.shadow`; a
  surface that leaves `shadow` nil keeps `Graphic.shadow`. See
  [Surfaces](surfaces.md).
- Like other `Graphic` fields, only the first `Graphic` with an element's ID
  counts.

A shadow never changes the element: its bounds, layout, hit-testing and
the `drawn` rectangle in `tree` stay the element's own. A click on a shadow
reaches whatever is under it.

## Host popups

`dagda.Palette` has a last field, `popup_shadow: Maybe(Shadow)`, in
logical points. `nil`, the default, paints none:

```odin
palette.popup_shadow = dagda.Shadow{offset = {0, 6}, blur = 14, color = {0, 0, 0, 120}}
app.palette = &palette
```

Every host popup casts it: menus and submenus (each over its parent),
dropdown lists, the colour picker, the spelling menu, the command palette
and tooltips. Popups are painted inside the window, so **a popup shadow is
cut off at the window edge**, and a menu that opens against the bottom of
the window shows no shadow below it. Canvas shadows are cut off the same way
at the clip their element is painted under: the fitted canvas, a zoom
region or a scroll container.

## Driver and inspector

`inspect`, `tree` and `--tree` report a shadow as a property of the
element; elements without one have no `shadow` key:

```json
{"id":2,"role":"shadow.card","kind":"rectangle", ...,
 "shadow":{"offset":{"x":0,"y":8},"blur":20,"spread":0,"color":"#1018285A","rgba":[16,24,40,90]},
 "actions":[]}
```

The in-window inspector lists it in the `style` row.

`capture <id>` crops to the element's `drawn_pixels`, without its shadow.
Add `--shadow` (`{"op":"capture","id":N,"shadow":true}`) to widen the crop to
every pixel the shadow may paint, inside the element's clip:

```sh
dagda-client "$SOCK" capture 2 --out card.png            # the card alone
dagda-client "$SOCK" capture 2 --shadow --out lifted.png # the card and its shadow
```

## Pixels across renderers

Shadows are rasterized on the CPU in output pixels, like gradients (#264):
signed-distance coverage of the grown shape, then three horizontal and three
vertical integer box blurs. The result is cached, so every renderer starts
from the same shadow raster.

- The software renderer (`--snap`, `capture`, headless runs) blends it over
  the backbuffer with exact arithmetic. Two `--snap` runs of the same state
  are byte-identical.
- A GPU renderer (Metal, OpenGL, Direct3D, Vulkan) uploads the raster once
  as a texture and blends it itself. Its blend can differ from the exact one
  by one level per channel: none on Intel's OpenGL driver, one at some pixels
  on Mesa's software OpenGL. Set `DAGDA_SHADOW_GPU_BLEND=0` to blend with the
  exact arithmetic on a GPU renderer too, at the cost below.

## Cost

- An app that sets no shadow does no shadow work: one alpha check per
  `Graphic` when the frame is rebuilt, one per drawn graphic and one palette
  lookup per popup.
- A shadow is rasterized once and cached (64 entries, 32 MiB) until its
  shape, size, sub-pixel position, scale, opacity or parameters change.
- Resizing re-rasterizes. For an unrotated rectangle the raster keeps only
  the corners and edges plus one blur-width of the straight middle and
  stretches the rest, and pixels under an opaque fill are not composited,
  so a panel that follows the window size stays cheap. On an Apple M4 with
  the software renderer, a 480 × 320 panel with a 24-point shadow resized
  every frame spends about 1 ms per frame on its shadow at 1× and 4 ms at
  2× (`test_shadow_resize_frame_time`; CI asserts it stays under half of
  the frame without the shadow).
- On a GPU renderer a cached shadow costs one textured draw per frame.
- The exact blend (the software renderer, or `DAGDA_SHADOW_GPU_BLEND=0`)
  reads the backbuffer under the shadow back every frame, as translucent
  gradients do. On a GPU renderer that read-back waits for the GPU to finish
  everything drawn before it, a millisecond or more per shadow, so the host
  keeps them few:
  - one read-back per shadow (pixels under an opaque fill are skipped in
    the blend, not split into separate read-backs), blended through exact
    lookup tables and uploaded through one reused streaming texture;
  - a run of sibling canvas shadows shares one read-back when no later
    shadow falls on anything drawn earlier in the run (so the pixels are
    exactly those of compositing each shadow just before its element).
    Cards spaced apart batch into one read-back; cards whose shadows fall
    on their neighbours still need one each. Consecutive buttons with
    surface shadows share one read-back the same way. A button with a
    pressed offset does not: its face moves and the shadow stays.
- Many cards with the read-back blend (`test_shadow_many_cards_bench`, 2× output 2880 × 1800,
  everything cached, median frame): with 30 cards spaced apart, about 8.8
  ms on Metal against 8.4 ms with no shadows; with 30 cards whose shadows
  overlap their neighbours, about 33 ms. See the table in the test's log.

## Example and tests

```sh
./scripts/odin.sh build examples/shadows -collection:dagda=. -out:build/shadows
./build/shadows --snap build/shadows.png
python3 examples/shadows/tests/e2e_shadows.py
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=. \
  -o:speed -define:DAGDA_SHADOW_BENCH=true -define:ODIN_TEST_NAMES=sdlhost.test_shadow_resize_frame_time
# Software against a GPU renderer, at 1x and 2x:
SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal ./scripts/odin.sh test dagda/sdlhost -collection:dagda=. \
  -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_NAMES=sdlhost.test_shadow_gpu_parity
```

`examples/shadows` lifts its card with the **Lift card** button or
**View › Lift card**. The e2e test checks the pixels at 1× and 2×, the
driver's inspect, capture and hit-test, an open menu's palette shadow, and
software against `metal` (macOS) or `opengl` (Linux).

## Limits

- Backdrop blur (blurring what is behind a popup) is not drawn: it would
  need a read-back of the whole window every frame.
- Text and labels take no shadow. A button's shadow is
  `Surface.shadow` on the state that is showing (#312).
- Inner (inset) shadows are not supported.
- On a path, `spread` with a sharp concave corner rounds the corner.
