# Seeing what the window draws

`inspect` tells an agent which elements exist and what they say. It cannot
tell it that a label overflows, that a button is clipped off the canvas, or
that a colour is wrong. For that, Dagda can return the pixels the host
actually painted, through the driver or from a headless run.

## Check your own change with `--snap`

Any Dagda app built on `sdlhost.run` or `sdlhost.run_multi` and
`sdlhost.parse_cli_args` accepts:

```sh
./scripts/odin.sh build examples/counter -collection:dagda=. -out:build/counter
build/counter --snap build/counter.png --tree build/counter.json
```

The app builds its first frame, calls `on_ready`, handles the rebuilds and
window events that startup queued, writes the PNG and the tree, and exits 0.
It needs no display server: unless the environment (`SDL_VIDEO_DRIVER`, or
its legacy spelling `SDL_VIDEODRIVER`) or the embedding process (an
`SDL_HINT_VIDEO_DRIVER` it set) says otherwise, it uses
SDL's `dummy` video driver, which needs no display server or GPU on Linux,
macOS or Windows (`SDL_VIDEODRIVER=offscreen` also works where SDL can create
an EGL context, as on Linux). Likewise it uses the
`software` renderer unless `SDL_RENDER_DRIVER` or `SDL_HINT_RENDER_DRIVER`
names another one. The host only fills hints that are unset, through the
guard that already protects `SDL_QUIT_ON_LAST_WINDOW_CLOSE`. When the run
ends, including after a failed startup, a hint it filled is unset again. A
value the caller programmed, which `SDL_Quit` would otherwise drop, is put
back at the caller's priority, so an `OVERRIDE` stays an `OVERRIDE`. If the
host cannot copy the caller's value, the run fails before `SDL_Init`, with
the hints untouched.

A default `--snap` uses one output pixel per window point. On a Retina Mac,
`SDL_VIDEODRIVER=cocoa SDL_RENDER_DRIVER=metal DAGDA_SDL_HIGH_PIXEL_DENSITY=1`
requests the display's native density for the snapshot. `--size` sets
logical dimensions. Check the resulting tree's `window`, `pixels` and
`scale` before comparing images. A live window requests native density
by default, and its driver capture reads that backing buffer. Hit testing
and pointer input use logical window points at every density.
`DAGDA_CONTENT_SCALE=1.5` renders a snapshot (or a live window) as
Windows does at 150%: the same logical tree, 1.5 times the pixels. See
[displays.md](displays.md#display-scale).

The host's own clock stays at launch: the caret is drawn steadily, nothing
blinks, and no tooltip delay elapses. Two headless runs therefore write
byte-identical PNGs **when the app's content is deterministic and the
configuration is the same**: the same fonts installed, window size, display
density, renderer, SDL version and environment. The host cannot freeze what
an app derives from its own sources. A clock the app reads, random numbers,
files, the network, or state that a background thread changes after startup
all reach the pixels unchanged. An agent can therefore:

1. snapshot before a change: `app --snap before.png --tree before.json`;
2. make the change and rebuild;
3. snapshot again, and look at `after.png`. A byte comparison proves nothing
   moved; when something did, the tree says which element and where.

To check one element, find it in the tree and crop the PNG to its
`drawn_pixels`. For example, in Python:

```python
tree = json.load(open("after.json"))
label = next(el for el in tree["elements"] if el["role"] == "counter.value")
print(label["text"], label["drawn"], label["drawn_pixels"])
```

## Export one canvas as a PNG (`sdlhost.render_png`, #288)

An app exports a single view (a slide, a chart) without its window:

```odin
png, ok := sdlhost.render_png(slide_canvas, &app, {480, 300}, tables, scale = 2)
```

It paints the canvas once on an SDL surface with the software renderer
— no window, no display server, and no SDL subsystem initialized or
shut down by the call — using the production drawing path and the same
borrowed tables `App` takes (passed as `sdlhost.Render_Png_Tables`).
`size` is logical pixels; `scale` (default 1) multiplies the output
(for HiDPI). Dimensions are validated before use (positive, finite,
one side at most `RENDER_PNG_MAX_PIXELS` after scaling). The returned
bytes are the caller's, freed with the same allocator; fonts, caches
and host tables live and die inside the call. Because nothing is shared
with a running window, it is safe to call from an action handler while
the editor stays up: the live renderer, pointer shape, focus and IME
are untouched, the exported frame has no focus ring, caret, tooltip or
menu chrome, and a failed export (bad size or scale) changes nothing.
`examples/export-png` shows the flow, including a windowless
`--export-only` mode that needs no usable video driver at all.

`--snap` and `--tree` may be given together or alone; they cannot be combined
with `--socket` or `--control-stdin` (a headless run exits after one frame).

`--final-frame DIR` writes `frame.png`, `tree.json` and `audit.json` (each
element's accessibility role and name, and where its text is laid out against
its box) into `DIR`. Alone it is a headless run like `--snap`; with
`--script` it writes once the script has finished. `dagda verify` is built on
it ([verify.md](verify.md)).

Under `sdlhost.run_multi` all three are taken from the first window, after
`on_start` has opened every window it opens. `--window N` takes them from
window N instead, and an unknown window exits 1. Under `run` the one window is
1 ([multiwindow.md](multiwindow.md#same-tooling-as-run)).

## Through the driver

A running app started with `--socket PATH` answers two more requests. Both
are read-only.

```sh
dagda-client PATH tree
dagda-client PATH capture --out window.png
dagda-client PATH capture 2 --out button.png    # one element, by object ID
dagda-client PATH capture 2 --shadow --out card.png  # the element and its drop shadow
```

### `{"op":"tree"}`

```json
{"ok":true,"frame_serial":3,
 "window":{"width":360,"height":180},
 "pixels":{"width":720,"height":360},
 "scale":{"x":2,"y":2},
 "elements":[{ ...the element exactly as inspect reports it...,
   "clip":{"x":0,"y":0,"width":360,"height":180},
   "drawn":{"x":16,"y":16,"width":328,"height":40},
   "drawn_pixels":{"x":32,"y":32,"width":656,"height":80}}]}
```

- `frame_serial` counts the host's frame rebuilds. It grows after every
  change, so a capture can be matched to the state it shows.
- `window` is the logical window size: the space of `bounds`, `hit-test` and
  the `--control-stdin` pointer commands.
- `pixels` is the render output, the size of a full capture. `scale` is
  pixels per logical point (2 on a high-density display).
- `clip` is the logical rectangle the element is painted under: the window
  for host chrome (menus, popups) and apps without a canvas, the fitted
  canvas for canvas elements, and the canvas and zoom region together for
  zoomed elements.
- `drawn` is where the element is painted, in logical points: its bounds (the
  axis-aligned box of a rotated element, or the stroked box for a level or
  upright `.Line`, #335) clipped by `clip` and the window.
- `drawn_pixels` is the same in output pixels: every pixel the element's
  rectangle touches, rounded outward, inside the clip's pixels. Clip edges use
  the host's own rule (a pixel is inside when its centre is), so the
  rectangle stops exactly where painting stops. For a level or upright `.Line`
  with an odd stroke width at 1×, `drawn_pixels` and `capture` round outward,
  as rectangles do.
- Both are `null` for an element that paints nothing: zero size (a closed
  menu's items) or clipped away.

The tree is the `inspect` reply with these keys added; `inspect` itself is
unchanged. The `--tree` file has exactly this shape.

### `{"op":"capture"}` and `{"op":"capture","id":N}`

The host paints the current frame with its renderer, reads the pixels back,
presents them (so the window shows what was captured), and replies. A capture
is not input and does not rebuild the frame. Keyboard focus, text focus,
selection, an IME composition, pointer, menu and popup state are left as
they were, no app callback runs, and no event is queued. `frame_serial` is
unchanged by it.

```json
{"ok":true,"frame_serial":3,"window":{...},"pixels":{...},"scale":{...},
 "id":2,
 "format":"png","encoding":"base64",
 "rect":{"x":16,"y":64,"width":328,"height":40},
 "rect_pixels":{"x":32,"y":128,"width":656,"height":80},
 "width":656,"height":80,
 "data":"iVBORw0KGgo..."}
```

Without `id` the PNG is the whole window and `rect` is the window. With `id`
it is cropped to that element's `drawn_pixels`, which do not include a drop
shadow ([Drop shadows](shadows.md)). Add `"shadow":true` (`dagda-client ...
capture 2 --shadow`) to widen the crop to every pixel the element's shadow
may paint inside its clip; an element without a shadow is cropped as before. `width` and `height` are the
PNG's own size. `dagda-client ... --out FILE` decodes `data` into `FILE` and
prints the reply with `"out":FILE` in its place.

Errors: `Unknown_Object` (no such ID), `Not_Drawn` (the element paints
nothing), `Malformed_Request` (an `id` that is not an unsigned integer),
`Capture_Failed` (the renderer could not read back or encode), and
`Capture_Unavailable` from a dispatcher without a host renderer (such as
`driver.dispatch` over a bare frame).

### Pixels depend on the renderer

A capture is what this renderer painted. The software renderer paints the
same bytes for the same frame; with `SDL_RENDER_DRIVER=software`, a driver
capture of a running window is byte-identical to a headless `--snap` of the
same state.

Plain rectangle fills and snapped 1-pixel borders snap to whole device pixels
under the pixel-centre rule `[ceil(x - 0.5), ceil(x + w - 0.5))` (#329),
matching `canvas_clip_rect`, axis-aligned lines, gradient fills, surface
rasters and GPU top-left rasterization. Rectangles already on whole device
pixels are unchanged, and adjacent fractional rectangles meet without gaps or
overlaps; a sub-pixel sliver that contains no pixel centre (for example
`[10.6, 10.8)`) paints nothing. Opaque axis-aligned fills match the software
renderer exactly on GPU renderers.

Filled and stroked ellipses and rounded rectangles have anti-aliased edges
(#300). A pixel the outline crosses blends the shape's colour with what lies
under it in proportion to how much of the pixel the shape covers; a pixel the
shape covers completely keeps exactly the shape's colour, and a pixel wholly
outside the element's bounds is untouched. A pixel test that expects an exact
colour should sample inside the shape, not on its outline. On GPU renderers,
anti-aliased edges of rounded rectangles and ellipses, translucent fills,
dashes, diagonal lines, rotated shapes and paths may differ from software by
at most one to two levels per channel (SDL software truncates both terms of
`(src * a) / 255 + (dst * (255 - a)) / 255`, while GPU renderers round in
floating point: up to one level for black or white, up to two for general
colours) — or by a few edge pixels for dash and diagonal geometry — because
each renderer uses its own blend rounding and triangle rasterization (#319). Plain rectangles without a stroke, rotated shapes,
gradients and paths are not anti-aliased.
[`examples/smooth-curves`](../examples/smooth-curves/) checks every edge pixel
of a switch track and knob at output scale 1 and 2, and
[`examples/renderer-parity`](../examples/renderer-parity/) verifies exact
snapped opaque fills and bounded edge tolerances across software, Metal and
OpenGL.

## For hosts: one registry of host operations

`tree` and `capture` are *host operations*: the pure frame cannot answer them.
A host registers each such op once on its `driver.Server`:

```odin
h.view_source = host_view_source(&h)
driver.server_register_view(&srv, &h.view_source) // registers "tree" and "capture"
driver.server_register_op(&srv, {name = "dialog", access = .Read, ctx = &h, handle = dialog_op})
```

- A window's own ops are listed once, in `host_register_window_ops`
  (`dagda/sdlhost/run_parity.odin`), which `run` registers against its window
  and `run_multi` against whichever window a request targets. An op added there
  reaches both runners. At most `driver.MAX_HOST_OPS` (48) ops fit on one
  server.
- A name is registered once per server. A second registration of the same
  name, or of a built-in op (`inspect`, `invoke`, ...), is refused
  (`Duplicate`, `Built_In`), so two features cannot silently replace each
  other's handler.
- Every request is validated and parsed once by `driver.parse_request`. It
  must be exactly one JSON object, by the full JSON grammar, with one string
  top-level `"op"` (JSON escapes decoded). The resulting `driver.Request`
  (`op`, the parsed `obj`, the `line`) is what the server, `dispatch`,
  `dispatch_edits`, registered handlers and an authorization gate all read, so
  they cannot disagree: `{"op":"capt\u0075re"}` is a capture everywhere. A
  request that is not valid JSON, has no string `"op"`, or has two top-level
  `"op"` keys in any spelling answers `Malformed_Request`, and no handler or
  gate runs. Handlers read their arguments from `req.obj` and do not parse the
  line again. Ordinary requests cost the same as before: one token pass and
  one parse.
- A handler that reports `applied` makes the server rebuild before replying,
  as after an `invoke`.

## For driver authorization (#175)

Every op, built-in or registered, has an access class.
`driver.request_access(&srv, line)` returns the class of a request line from
the same validated parse the router uses (and `driver.op_access(&srv, op)` the
class of a name). The server does not enforce it yet; it is the one place an
authorization gate decides whether a connection may run a request:

| Class | Ops | Why |
| --- | --- | --- |
| `Read` | `inspect`, `hit-test`, `edits`, `tree` | semantic state the app chose to expose |
| `Capture` | `capture` | pixels show everything painted, including content an app keeps out of its semantic tree |
| `Mutate` | `invoke`, `preview`, `commit` | change app state |

A gate should check the class before the handler runs and answer a denied
request with its own error code, without dispatching it. Capture is a
separate class so an app can allow inspection but not screenshots.

Driver mutations reach the app with `current_action_origin() == .Driver`.
Input injected through `--control-stdin` (and #147 scripts) enters SDL's
event queue as ordinary input, so the app sees `.Local`. The two stay
distinguishable, and a gate on the driver socket does not cover
`--control-stdin`, which only the launching process can write to.

## Limits

- `drawn_pixels` covers the element's rectangle. The keyboard focus ring,
  painted up to 3 points outside it, is not included; capture the window, or a
  parent, to see it. Neither is a drop shadow unless the capture asks for it
  with `"shadow":true`.
- An editable label that has focus is drawn unrotated, while `drawn` still
  reports the rotated box.
- Element styles beyond `Label_Style` (button colours, decoration tints) are
  not in the tree yet; the pixels show them.
- Headless runs settle only what startup queued (up to 256 events). A rebuild
  that an app requests later from another thread is not waited for.
- Captures are base64 in one reply line: a 4K window at 2x can be several
  megabytes.
