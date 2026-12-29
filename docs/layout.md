# Layout Containers

Dagda's canvas layout engine (`dagda/layout.odin`, `dagda/layout_containers.odin`,
`dagda/sdlhost/layout.odin`, `dagda/sdlhost/layout_containers.odin`) computes
ordinary `Canvas_Element.bounds` rectangles from a declarative tree of
containers and leaf elements. Because the output is plain `Canvas_Element`
bounds in logical canvas coordinates, hit-testing, scroll containers, driver
`inspect`/`tree`, `capture`, and `dagda verify` all work unchanged.

## Containers

| Kind | Constructor | Behaviour |
| --- | --- | --- |
| `.Element` | `dagda.layout_element` | Leaf bound to `Canvas.elements[element_index]`. |
| `.Row` | `dagda.layout_row` | Horizontal flex container with `gap`, `padding`, `align`, `justify`, and per-child `grow`/`shrink`. |
| `.Column` | `dagda.layout_column` | Vertical flex container with `gap`, `padding`, `align`, `justify`, and per-child `grow`/`shrink`. |
| `.Stack` | `dagda.layout_stack` | Overlay container: flow children share the padded inner box with horizontal `align` (mirrored in RTL) and vertical `valign` (defaults to `align`). Children can override placement with `align_self` and `valign`. |
| `.Wrap` | `dagda.layout_wrap` | Wrapping row container for chips and reactions: wraps flow children across lines separated by `cross_gap` (defaults to `gap`), with per-line `justify`, `align`, and `grow`/`shrink`. |

Every node supports `.Auto`, `.Fixed`, and `.Percent` sizing (`width`,
`height`), `min_width`/`max_width`/`min_height`/`max_height` clamping,
`grow`/`shrink` flex weights, `align_self`/`valign` overrides, and
`position = .Absolute` (via `dagda.layout_absolute`).

## Text Measurement Integration

Inside an `App.canvas` builder, `sdlhost.layout_canvas`,
`sdlhost.layout_measure_canvas`, and `sdlhost.layout_canvas_in_rect` measure
`.Auto` text elements through `sdlhost.measure_text` and
`sdlhost.measure_styled_text` ([Text Measurement](text-measurement.md)),
adding the label's box padding (`LABEL_INSET` / `Label_Style.inset` and 12pt
vertical padding) so laid-out labels match what `label_draw` paints and what
`dagda verify` checks.

When a label is listed in `App.wrap_text_targets`, the solver passes its
allocated width (after padding and flex sizing) as the wrapping width hint, so
wrapped paragraphs, styled spans, and multiline composers compute their exact
wrapped heights automatically.

## Measuring and Placing Subtrees (Scrollable Content)

To lay out variable-height content inside a `Scroll_Container`:

```odin
content_sz, _ := sdlhost.layout_measure_canvas(canvas, timeline_col, avail_width = content_w)
_ = sdlhost.layout_canvas_in_rect(&canvas, timeline_col, {0, 0, content_w, max(content_sz.height, viewport.height)})
```

`layout_measure_canvas` returns the tree's intrinsic size without mutating
`canvas.elements`, and `layout_canvas_in_rect` writes bounds relative to the
given rectangle (such as `{0, 0, content_w, content_h}` for scroll content).
Explicit-font variants (`layout_canvas_with_font`,
`layout_measure_canvas_with_font`, `layout_canvas_in_rect_with_font`) are also
exported for tests and worker threads that own their own `sdlhost.Font`.

### Scrolling without a rebuild

When a `Scroll_Container` scrolls (wheel, trackpad, momentum or a scroll
bar drag), the host does not call your builder. It moves the container's
children to the new offset and repaints. The frame it makes is the one a
rebuild at that offset would make. Scroll positions are rounded to whole
output pixels, so content moves by whole pixels.

The host rebuilds instead when the frame depends on the offset in a way a
move cannot reproduce:

- the builder read the container's offset (`scroll_offset_of`,
  `scroll_visible_rows`, `scroll_overscroll_of` or `scroll_prepare_offset`);
- the container is a virtual list;
- the container holds another scroll container or the focused text field;
- a popover, menu, dropdown, tooltip or transition is showing, the frame has
  canvas zoom, text paths, inline links or inline images, or a label
  selection is being dragged.

To check that a move matches a rebuild, set `DAGDA_SCROLL_CHECK=1`. The host
then rebuilds after every move as well, and prints each element the rebuild
places elsewhere to stderr, as `dagda: SCROLL_CHECK ...` lines.

## Right-to-Left (RTL)

`Layout_Direction` (`.Inherit`, `.LTR`, `.RTL`, `.Auto`) controls horizontal
flow and logical `Start`/`End` alignment:

- `.Inherit` (default zero value) inherits the parent container's resolved
  direction (`.LTR` at the root).
- `.RTL` mirrors `Row` and `Wrap` flow right-to-left and maps `Start` to the
  right edge and `End` to the left edge in `Row`, `Wrap`, `Column` cross-axis,
  and `Stack` horizontal alignment.
- `.Auto` resolves paragraph direction from the first strong UAX #9 character
  (P2–P3) in descendant text elements.
- `dagda.layout_direction_for_text(text)` and
  `dagda.layout_direction_from_bidi(dir)` convert a paragraph string or
  `Bidi_Direction` directly.

## Determinism

`dagda.layout_compute`, `layout_measure`, and `layout_compute_rect` are pure
functions of their inputs in logical canvas points. The same tree, canvas size,
and measurements produce identical `Rect` bounds across platforms, display
densities (1× and 2×), and fractional text scales (such as 1.25× or 1.5×).

## Example and Verification

See [examples/layout-containers](../examples/layout-containers/) for a chat
workspace with a resizable split pane, a scrolling column of variable-height
bubbles with reaction chip wrap rows and overlay badges, RTL mirroring, and a
composer that grows to five lines and then scrolls:

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
./build/dagda verify examples/layout-containers
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/layout-containers/tests/e2e_layout_containers.py
```
