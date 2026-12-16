# Hover Row Actions

Demonstrates `App.hover_targets` and `App.on_hover_change` (#400) inside a
variable-height virtual message list (`examples/variable-virtual-list`
patterns):

- Each visible message row's container rectangle is passed to
  `sdlhost.set_hover_targets` as an exact-length slice (no zero padding).
- Moving the pointer over a row fires `App.on_hover_change` once, triggering a
  single rebuild that reveals the row's action toolbar (**Edit**, **Delete**,
  **Pin**, **React**, **More**) and highlights the row.
- Every action button, dropdown option, and popover item derives a stable
  `Object_Id` from its message row ID so keyboard activation (`Tab` -> `Enter`)
  and driver `invoke` always act on the intended row regardless of pointer
  position. `App.on_focus_change` keeps a row's toolbar visible while keyboard
  focus is inside it.
- Opening the **More** dropdown or the **React** popover from the revealed
  toolbar freezes the reported hover stack so the toolbar and anchor remain
  alive while interacting with the popup, then re-evaluates hover when it
  closes.
- Moving across the row's text label and revealed toolbar buttons keeps the
  same target hovered with zero extra callbacks and zero extra rebuilds.
- Scrolling with the wheel while the pointer stays still updates the hovered
  row automatically; deleting the hovered row transfers hover to the next row
  under the pointer; leaving the window hides the toolbar.
- Agents reach the same callback and rebuild through `dagda-client <sock> hover
  <id>` / `hover clear` (or `dagda input move`).

## Build and run

```sh
./scripts/odin.sh build examples/hover-actions -collection:dagda=. -out:build/hover-actions
./build/hover-actions
```

## Run the e2e test

```sh
SDL_VIDEODRIVER=dummy python3 examples/hover-actions/tests/e2e_hover_actions.py
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/hover-actions/tests/e2e_hover_actions.py
```
