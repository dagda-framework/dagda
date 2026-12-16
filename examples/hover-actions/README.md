# Hover Row Actions

Demonstrates `App.hover_targets` and `App.on_hover_change` (#400) inside a
variable-height virtual message list (`examples/variable-virtual-list`
patterns):

- Each message row's container rectangle is listed in `App.hover_targets`.
- Moving the pointer over a row fires `App.on_hover_change` once, triggering a
  single rebuild that reveals the row's action toolbar (**Edit**, **Delete**,
  **Pin**, **React**) and highlights the row.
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
