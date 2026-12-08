# Modifier-clicks on editable canvas objects

A slide canvas often needs two meanings for a press inside an editable text
box. A plain press places the caret. Shift+press or Ctrl+press (Cmd+press on
macOS) adds the box to, or removes it from, the selection of objects and
leaves text editing. Dagda lets the app see a press's modifiers and claim a
modified press before the host's text handling (issue #259).

```odin
sdlhost.run(sdlhost.App{
	canvas                = canvas,
	on_pointer            = pointer,            // receives Pointer_Event.modifiers
	text_edit             = {enabled = true, on_commit = commit},
	editable_text_targets = state.editable[:],
	edge_zones            = state.zones[:],
	claim_modified_press  = claim_modified_press,
}, opts)

claim_modified_press :: proc(data: rawptr, hit: sdlhost.Hover_Event, mods: sdlhost.Key_Mods) -> bool {
	return mods & {.Shift, .Ctrl, .GUI} != {}
}
```

## Contract

- **Modifiers on every gesture.** `Pointer_Event.modifiers` (`Key_Mods`: `Shift`, `Ctrl`, `Alt`, `GUI`) holds the modifiers held when the press arrived, on borders, handles, interiors and empty canvas alike. Like `region`, they are captured at the press: Move, Release and Cancel repeat them, even if a key goes up mid-drag. `Ctrl` is Control on every platform, and `GUI` is Command on macOS.
- **Event order.** The host reads modifiers from the key events it has dispatched before the press, never from `SDL_GetModState()`, which may already include keys queued after it. So a plain click, a Shift click and a plain click queued back to back report none, Shift, none. When the window gains focus, the keyboard's current state is the starting point, so a modifier pressed in another window still counts.
- **The claim.** `App.claim_modified_press` is asked on a left press, with at least one modifier held, inside the interior of an editable canvas label. It runs before any text handling. Return true to claim the press:
  - any focused field is blurred, which cancels an active IME composition as every blur does;
  - no caret is placed and no text selection starts;
  - `App.on_pointer` gets an ordinary Interior Press, Move and Release carrying the modifiers.
- **Defaults stay.** If the hook returns false or is nil, nothing changes: Shift+press extends the field's selection, other modifiers place the caret as a plain press does, and a plain drag selects text. The hook is never asked for:
  - plain presses;
  - edge-zone presses (bands and handles already reach `App.on_pointer` with their region, and keep their capture);
  - presses outside editable labels;
  - presses taken by an open menu, popup or modal trap, or during a captured gesture.

## Injecting modified clicks

Modified clicks enter SDL's queue as real mouse events. The modifiers are carried on the click's own events and held for that gesture only. They neither press nor release the keys someone (or `hold`) is holding, and a click that fails part way leaves nothing held.

| Path | Form |
| --- | --- |
| `--control-stdin` | `shift+click X Y`, `ctrl+click X Y`, `cmd+click X Y`, `ctrl+shift+click X Y`, `alt+double-click X Y` |
| `--control-stdin`, held keys | `hold ctrl`, then `down X Y`, `move X Y`, `up X Y`, then `release ctrl`. These are real key-down and key-up events, as a person's. |
| Driver `input` op | `{"op":"input","kind":"click","x":X,"y":Y,"modifiers":"ctrl+shift"}` (also `double-click`) |
| `dagda` CLI | `dagda input click --role slide.body --modifiers shift` |

Modifier names are `shift`, `ctrl`, `alt` (`option`), `cmd` (`gui`, `super`, `meta`) and `primary`, which is Cmd on macOS and Ctrl elsewhere, joined by `+`. The driver refuses a `modifiers` value that is not a valid string, or that is sent on another kind, with `Malformed_Request` and queues nothing.

## Example and test

[examples/modifier-select](../examples/modifier-select/) has two editable text boxes with edge zones and a shape. Its acceptance test drives the real window over `--control-stdin` and a separate `dagda-client` on the dummy and offscreen drivers:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/modifier-select/tests/e2e_modifier_select.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/modifier-select/tests/e2e_modifier_select.py
```
