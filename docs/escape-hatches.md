# Custom drawing, native handles and embedding

## Paint one element

Use `.Custom` on a canvas element with its own stable ID, dotted role,
accessible text and bounds. Register the same ID once in
`App.custom_drawings`. The chart in [custom-draw](../examples/custom-draw/)
switches datasets when its `Activate` handler runs. A click and a driver
invocation both call that handler.

```odin
s.elements[0] = {info={17,"chart.samples"}, kind=.Custom, text="Samples", bounds={20,20,200,120}}
s.drawings[0] = {id=17, corner_radius=16, paint=paint}
```

`paint(user_data, id, ctx)` runs on the host thread during a rebuild.
Use `ctx.size` for the element's logical width and height. The origin is
the top left of the element. The initial layer is transparent. Keep the
context within this callback. Colours are straight-alpha RGBA.

| Call | Geometry in local canvas units |
| --- | --- |
| `draw_fill_rect(ctx, box, color)` | Filled rectangle |
| `draw_stroke_rect(ctx, box, width, color)` | Border inside the rectangle |
| `draw_segment(ctx, a, b, width, color)` | Straight line with square caps |
| `draw_polygon(ctx, points, color)` | Filled closed path through local points, using the even-odd rule |
| `draw_string(ctx, at, text, height, color)` | Single line of UI text positioned at its top left |
| `draw_rgba(ctx, box, w, h, pixels)` | Stretch tightly packed RGBA8 pixels into a rectangle. The buffer is borrowed for the call. |

Keep the drawing table in app-owned storage for the lifetime of the host.
Draw from the current model. When its contents change, **increment the entry's
`revision` and rebuild**. Returning true from an action handler already
requests that rebuild. For worker updates, publish model data under your lock,
call `request_rebuild` with the window's rebuild handle and copy the new
revision into the table in the host-thread builder.

Dagda retains the raster between revisions. Resizing the layer or changing
its output density also reruns the callback. The raster is bounded to
16,384 pixels per side and 16,777,216 pixels total; a larger layer is painted
at a reduced size and stretched to its bounds. If painting fails (for example
`draw_rgba` cannot create a texture), the element is left blank for that frame.
A custom drawing is activatable by default; set `disabled = true` on a purely
decorative one to take it out of Tab order and click and `invoke` handling.
The compositor applies the corner radius, canvas and scroll
clips, element rotation and group opacity to the completed layer. Hit testing
follows the same rotated rectangular bounds and scroll clip as other canvas
graphics. The driver reports `kind="custom"`, `actions=["activate"]` and the
normal tree and capture geometry. Capturing a settled frame reuses the layer.

Large, frequently changing layers incur a texture readback on each invalidation.
The public API exposes drawing primitives and RGBA input. A portable app-owned
GPU target would also need renderer synchronization, damage invalidation,
target lifetime and a software fallback for exports and headless capture.
Dagda keeps ownership of its renderer and intermediate targets.

## Borrow a platform handle

Call `sdlhost.native_window()` from a host-thread callback such as
`App.on_ready`. Under `run_multi` the result belongs to the window whose
callback is running. Check the backend before interpreting the fields.

| Backend | Fields |
| --- | --- |
| `.Cocoa` | `window` is an `NSWindow *` |
| `.Win32` | `window` is an `HWND` |
| `.X11` | `display` is a `Display *`, `xid` is the integer X11 Window |
| `.Wayland` | `display` is a `wl_display *`, `window` is a `wl_surface *` |
| `.None` | Zero fields, including on dummy, offscreen and embedded canvases |

Use the handle as a borrowed parent for platform integrations. Query it
where needed and keep native calls on the host thread. The platform and
SDL own the objects. Using this API to change anything Dagda manages is
unsupported, including the renderer, content view, event loop, size,
fullscreen state, focus, IME and destruction.
[native-window](../examples/native-window/) prints the handle type and field availability.

## Drive a canvas from another event loop

Create an SDL surface at the desired **pixel** size and pass its separate
**logical** size to `embed_surface`. The returned session borrows that
surface, the canvas builder's data and the drawing tables. Each
`embed_step` rebuilds and paints a complete frame on a software renderer.
It returns when the pixels are ready for the embedding app to display.
The caller chooses when to step and owns the native event queue.

```odin
e := sdlhost.embed_surface(surface, {120,80}, canvas, &panel, tables, activate)
if e == nil { return false }
defer sdlhost.embed_destroy(e)
if !sdlhost.embed_step(e) { return false }
// On activation, translate the native location into top-left logical points.
if sdlhost.embed_click(e, point) == .Applied {
	if !sdlhost.embed_step(e) { return false }
}
```

Call all session procedures on the same UI thread. Keep the canvas backing
storage valid through the next rebuild. When replacing the surface or
changing its logical size, create a new session. Destroy the old session
before releasing its surface. No SDL video subsystem initialization is
required. The surface can outlive the session.

On macOS, `embed_present_image_view(e, view)` copies the completed bitmap
to a caller-supplied `NSImageView`, an `NSView` subclass. Use it after
a successful step on the main thread. The image's logical size and pixel
dimensions preserve the backing scale. AppKit retains its own image, so a
subsequent frame can reuse the surface. The host lays out the image view,
maps input into image coordinates (including any scaling or margins), and
owns the enclosing window. [embedded-canvas](../examples/embedded-canvas/)
exercises this with a detached view.

Embedding currently supports canvas drawing and point activation. Native
keyboard focus, text input, accessibility bridging, timers, driver sockets
and SDL window adoption belong to the full window host. Windows and Linux
embedders can present the supplied surface with their own toolkit.
