# Editable canvas box

Click inside the box to edit its multiline text. Drag the border to move the box, or drag a corner or side handle to resize it. Escape rolls a drag back. Releasing the button accepts the rectangle as one undoable edit. The same rectangle is available through the driver's revision-checked `set_rect` edit.

From the repository root, launch the example with the pinned compiler.

```sh
./scripts/odin.sh run examples/box-edit -collection:dagda=.
```

## Input and drawing

- Set `App.on_hover` to receive the latest passive motion at most once per host frame. The event has a logical point, a hit flag, a stable object ID when hit, and an edge region. Leaving the window delivers a targetless event. Canvas apps receive canvas coordinates, including for points outside the fitted canvas. Flow apps receive window coordinates.
- Set `App.pointer_shape` to select an SDL system cursor. The host also resolves the shape at button-down so a drag can start without a preceding move. The shape stays fixed through capture. Returning `.Auto` uses the text cursor inside an editable field and the default cursor elsewhere. The control command `window-info` reports the resolved shape even when a headless backend has no system cursors.
- Supply `App.edge_zones` for editable canvas elements with an `on_pointer` handler. Each entry sets the inward band width and optional handle square size in logical canvas units. The eight handles take precedence over the band. The remaining interior places or drags the text selection. An edge press captures the box ID and region through move, release or cancel. It preserves the original field, selection and preedit.
- Use `.Frame` for a stroked rectangle and `.Handle` for a filled square. `sdlhost.edge_handle_bounds` returns the same geometry the host uses for hit-testing. Both kinds appear in driver inspect with their own stable IDs and roles. Presses and driver hit-tests pass through them to the underlying element. `App.decoration_colors` optionally assigns a color role by ID.

Keep backing arrays for the borrowed slices alive through `sdlhost.run`. The example refreshes their entries in its canvas builder. The application owns selection, preview geometry, revisions and undo. Apps can keep using ordinary text and pointer handling without registering these hooks or zones.

## Acceptance

The fixture uses injected SDL events and a separate driver client. It checks rendered pixels, resolved cursor shapes, text selection, composition, and geometry history.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/box-edit/tests/e2e_box_edit.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/box-edit/tests/e2e_box_edit.py
```
