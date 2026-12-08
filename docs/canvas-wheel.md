# Plain and Shift wheel over a canvas

Canvas apps that zoom and pan their own content (`App.canvas_zoom` +
`App.on_zoom`) can receive unconsumed mouse-wheel and trackpad scroll events
through `App.on_wheel` (`sdlhost.Wheel_Handler`).

## Callback contract

```odin
on_wheel :: proc(data: rawptr, ev: sdlhost.Wheel_Event) -> bool {
	s := (^State)(data)
	s.zoom.pan.x += ev.dx * 24
	s.zoom.pan.y -= ev.dy * 24
	return true // mark handled and request a frame rebuild
}
```

`sdlhost.Wheel_Event` fields:

- `dx, dy: f32` — fractional deltas (preserving high-resolution wheels and
  two-finger trackpad scrolling) with `SDL_MOUSEWHEEL_FLIPPED` already
  normalised (`+dx` scrolls right, `+dy` scrolls up).
  - **Shift+wheel**: when `.Shift` is in `modifiers` and native `dx == 0` with
    `dy != 0`, the host maps Shift+vertical wheel once to horizontal scrolling
    (`dx = -dy, dy = 0`). When a platform or trackpad already supplies a native
    horizontal delta (`dx != 0`), it is preserved untouched so Shift is never
    applied twice.
- `point: dagda.Point` — pointer position in canvas coordinates (mapped through
  `Frame.zoom_transform` when `Canvas_Zoom` is active over the zoomed region,
  or `Frame.transform` otherwise; wheel events in the letterbox outside the
  fitted canvas are ignored).
- `window_point: dagda.Point` — pointer position in logical window coordinates.
- `modifiers: sdlhost.Key_Mods` — modifiers held for the event, read in event
  order from the host's tracked modifiers (or scoped modifiers on injected
  driver events), matching `#259` modifier-clicks.

Return `true` to mark the event handled and request a frame rebuild; return
`false` to leave it unhandled without rebuilding.

## Precedence

Wheel events follow a fixed precedence order:

1. **Inspector, command palette, menus, and popups** (dropdown lists, colour
   pickers) own wheel input while open.
2. **Scroll containers** (`App.scroll_containers`) consume non-Ctrl/Cmd wheel
   events when the pointer is inside the container's viewport.
3. **`App.on_zoom`** consumes Ctrl+wheel (and Cmd+wheel on macOS) and pinch
   gestures.
4. **Focused editable text field**: when an editable field is focused and the
   pointer lies inside its bounds, plain/Shift wheel over the field is consumed
   rather than panning the canvas beneath it; wheeling elsewhere on the canvas
   still reaches `App.on_wheel`.
5. **`App.on_wheel`** receives remaining unconsumed canvas wheel events.

## Driver and CLI injection

The driver `"input"` op supports `"kind":"wheel"` with optional `"modifiers"`
and `"flipped"` so pan and zoom can be tested headlessly:

```json
{"op":"input","kind":"wheel","x":380,"y":200,"dx":0.25,"dy":-0.5,"modifiers":"shift"}
```

And via the `dagda` CLI:

```sh
dagda input wheel --x 380 --y 200 --dy -1 --modifiers shift
```

## Example

See [examples/canvas-wheel/main.odin](../examples/canvas-wheel/main.odin) and
[examples/canvas-wheel/tests/e2e_canvas_wheel.py](../examples/canvas-wheel/tests/e2e_canvas_wheel.py).
