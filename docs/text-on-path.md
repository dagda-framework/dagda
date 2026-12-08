# Text on a path

A read-only canvas `.Label` element can bend its styled text run along a curve
— a circular or elliptical arc, a full circle/ellipse, a cubic Bézier, or a
polyline — by binding a `sdlhost.Text_Path_Entry` to its stable `Object_Id` in
`App.text_paths`.

Each grapheme cluster is centred on the path at its shaped advance (preserving
OpenType kerning, GPOS offsets, and font fallback such as Hangul) and rotated
to follow the path's tangent. Per-run styles from `App.styled_texts` (family,
size, bold, italic, colour) and `App.label_styles` apply as they do on straight
labels.

## Declaring a text path

Attach a `Text_Path_Entry` to any read-only `.Label` element on a `Canvas`:

```odin
State :: struct {
	elements:   [1]dagda.Canvas_Element,
	text_paths: [1]sdlhost.Text_Path_Entry,
}

// Upward arc (180° -> 360° clockwise in y-down canvas coordinates)
s.text_paths = {
	{
		id   = 1,
		path = dagda.Path_Arc{
			center = {240, 200},
			radii  = {120, 120},
			start  = 180,
			sweep  = 180,
		},
		options = {
			align = .Center,
			side  = .Outside,
		},
	},
}
```

Pass `text_paths = s.text_paths[:]` in `sdlhost.App` (borrowed, refreshed on
the host thread like `graphics`, `gradients`, and `styled_texts`).

## Path types

All coordinates are in **canvas units** (y pointing downward) and angles are in
**degrees** clockwise from `+X` (`0°` = right, `90°` = down, `180°` = left,
`270°` = up):

- `dagda.Path_Arc{center, radii, start, sweep}` — circular arc (`radii.x == radii.y`),
  elliptical arc, or full circle/ellipse (`sweep = 360` or `-360`). Positive
  `sweep` runs clockwise; negative `sweep` runs counter-clockwise.
- `dagda.Path_Cubic{p0, p1, p2, p3}` — cubic Bézier curve.
- `dagda.Path_Polyline{points, closed}` — piecewise-linear path (open or closed).

## Placement options (`dagda.Path_Text_Options`)

- `start_offset`: start of the alignment window in canvas units along the path
  (clamped to `[0, path_length]`; non-finite values are rejected).
- `align`: `.Start` (default), `.Center`, or `.End` within the alignment window
  `[window_start, path_length]` (`.Center` and `.End` distribute only the
  window's remaining free length).
- `side`: `.Outside` (default; glyphs follow the path tangent) or `.Inside`
  (adds `180°` so glyphs sit on the opposite side of the curve).
- `overflow`: `.Clip` (default; drops clusters whose centre falls outside
  `[window_start, path_length]`) or `.Squeeze` (uniformly scales cluster
  advances by `(path_length - window_start) / text_width` to fit inside the
  window when the text is longer; positive-width text with zero remaining
  capacity produces no layout rather than piling glyphs at the endpoint).

## Styling, kerning, and fallback

- Per-run styles (`App.styled_texts`) control family, font size, bold, italic,
  and RGBA colour along the curved run.
- Shaping reuses Dagda's `kb_text_shape` + FreeType pipeline (`shape_line_range`),
  preserving kerning pairs (such as `AV` / `To`) and automatic fallback glyphs
  (such as Hangul).
- Editing is not performed directly on a curved path: apps edit text in a
  straight editable field while focused and show the curved label when
  unfocused.

## Driver inspection and hit-testing

- `inspect` reports the element's `text` like any `.Label`, plus a `"text_path"`
  object with `kind` (`"arc"`, `"cubic"`, or `"polyline"`), `path_length`,
  `placed_width`, `scale`, `clipped`, and the measured `extent` rectangle
  (in window coordinates) and `canvas_extent` (in canvas coordinates).
- Hit-testing (`hit-test` and pointer hover) checks the measured rotated glyph
  extent so apps can select and size around the actual curved text.

## Renderer parity

Curved glyphs are rasterized deterministically from shaped FreeType alpha
bitmaps at physical pixel resolution into a cached RGBA32 buffer and composited
identically on SDL3's software renderer and GPU renderers (OpenGL, Mesa
`llvmpipe`, Metal, Direct3D), matching across 1× and 2× display scales and
`--final-frame` / `--snap` PNG capture.

## Example

See [examples/text-on-path/main.odin](../examples/text-on-path/main.odin) and
its acceptance test
[examples/text-on-path/tests/e2e_text_on_path.py](../examples/text-on-path/tests/e2e_text_on_path.py).
