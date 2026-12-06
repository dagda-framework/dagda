# Toggle buttons

Formatting controls can display three values. Off means the selection has none of the formatting, on means it all has the formatting, and mixed means the selection contains both. The app derives that value from its document and selection. Dagda displays it and exposes it for inspection. A button with no toggle declaration keeps its existing appearance and behavior.

A Bold button should display mixed when only part of the selection is bold. A change of selection refreshes the displayed and inspected value without sending an activation. Pointer, keyboard, and driver activation each reach the app's existing command exactly once. The app decides the state to publish after activation. A driver can read it without moving the writer's selection.

## API

Declare toggle states in a borrowed slice on `sdlhost.App.toggle_buttons` using `dagda.Toggle_Button` and `dagda.Toggle_State` (`.Off`, `.On`, `.Mixed`). Ordinary button declarations (`dagda.Element` / `dagda.Canvas_Element` with `kind = .Button`) keep their exact existing struct shape and positional compatibility.

```odin
toggles: [1]dagda.Toggle_Button

// Inside the host-thread view or canvas builder:
state.toggles[0] = {id = BOLD_ID, state = state.bold} // .Off, .On, .Mixed, or nil to unbind

app := sdlhost.App{
	// ...
	toggle_buttons = state.toggles[:],
}
```

- **Unbound slots**: `state = nil` leaves a slot unbound so fixed-size backing arrays can clear entries in place without reslicing (`dagda.Object_Id(0)` is valid).
- **Resolution**: On each rebuild, the host resolves `App.toggle_buttons` onto `Frame.toggle_buttons`, keeping only `.Button` elements present in the frame with an explicit valid state (first valid entry wins for duplicate IDs). Non-button elements and ordinary buttons omitted from the table are unaffected.
- **Semantic adapters**: Read the resolved state from any `dagda.Frame` with `dagda.toggle_state_of(frame, id) -> (state: dagda.Toggle_State, ok: bool)`.
- **Driver `inspect`**: Toggle buttons include `"toggle":"off"`, `"toggle":"on"`, or `"toggle":"mixed"` before `"actions"`. Ordinary buttons omit `"toggle"`. Reading `inspect` never fires an activation or moves the writer's selection.
- **Painting & transient input**: Persistent `.Off`, `.On` (full-width bottom accent bar), and `.Mixed` (centered half-width bottom dash) states paint distinct fills, borders, and indicator geometry independent of transient mouse or Space press feedback. Ordinary buttons paint identically to before.
- **Activation & focus preservation**: Mouse click, keyboard `Enter`/`Space`, and driver `invoke` each call `App.handle` once with `.Activate` and their existing `Action_Origin` (`.Local` or `.Driver`). A state-only rebuild fires zero activations. Combine with `App.keep_text_focus_on_press` on toolbar chrome to activate a toggle button without blurring the focused field or losing directional selection.

## Example and acceptance test

See [examples/toggle-buttons](../examples/toggle-buttons/) for a runnable example combining a tri-state Bold button, an ordinary button, and an editable field with `keep_text_focus_on_press`:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toggle-buttons/tests/e2e_toggle_buttons.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toggle-buttons/tests/e2e_toggle_buttons.py
```
