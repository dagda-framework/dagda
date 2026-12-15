# Dashed strokes (#240)

`sdlhost.Graphic` gains two optional fields, appended after the existing
fields so their order is unchanged:

```odin
dash_length, dash_gap: f32 // canvas units along the contour
```

Set both on a Graphic stroke to dash the contours of `.Rectangle`,
`.Frame`, `.Line` and `.Ellipse` elements — one canvas element per dashed
shape instead of dozens of individual `.Line` elements (the empty-slide
placeholder workaround). For `.Frame`, an explicit Graphic stroke replaces
the host decoration outline for that element; frames without one keep
their decoration colours, and hit-testing still passes through the frame
decoration to the element beneath.

## Semantics

- The pattern starts at the contour start (top-left of a rectangle, the
  +x point of an ellipse, the start point of a line) and runs clockwise;
  a dash running past the seam of a closed contour is truncated there.
  Lines keep square caps on their first and last dash only; interior
  dashes are butt-capped so gaps stay gaps. Gaps show whatever is beneath
  (the fill, for a filled shape, including when rotated).
- **Solid fallback:** either field zero, negative, NaN or infinite, a
  collapsed stroke band (stroke at least half the bounds in either
  dimension), or a zero-length line all draw the ordinary solid stroke.
- **Zoom and density:** lengths are canvas units, scaled by the canvas
  zoom and window density like `stroke_width`, so the same pattern reads
  at 1x and 2x. Each phase is at least one device pixel and the band at
  least one device pixel thick, so sub-pixel strokes and tiny patterns
  still paint; interval count per contour is capped (1024) by scaling
  the pattern up proportionally, keeping tiny dash+gap work bounded at
  any zoom.
- Corners follow the rounded contour (corner sampling is fixed-count,
  so a rounded outer contour over a square inner one — radius 2 with
  stroke 4 — dashes normally). Drawing respects the usual canvas and
  window clipping; a shape partly outside the canvas is cut at its edge,
  with dash phase still measured from the contour start.
- A level or upright `.Line` (zero-height or zero-width bounds) dashes
  along its stroke band, which is the clip across the line (#320), and the
  driver's `drawn`, `drawn_pixels`, `capture` and `hit-test` report that
  stroked box (#335).

## Upgrade note (combined v0.10.0 note)

Named-field `Graphic` literals are unaffected. **Positional** `Graphic`
literals must append two trailing zero values for the new fields (keeping
the solid stroke), or switch to named fields:

```odin
// before: {id, fill, stroke, width, radius, start, end, image_id, fit}
// after:  {id, fill, stroke, width, radius, start, end, image_id, fit, 0, 0}
```

## Example

`examples/dashed-strokes` declares fourteen dashed/solid shapes as
fourteen elements, including level and upright lines; `examples/dashed-strokes/tests/e2e_dashed_strokes.py` checks
real PNG pixels and the driver element count on `dummy` and `offscreen`
at 1x and 2x.
