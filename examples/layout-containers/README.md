# Layout Containers Example

Demonstrates Dagda's layout containers (`Row`, `Column`, `Stack`, `Wrap`, and
right-to-left mirroring) on a chat workspace canvas:

- **Resizable split pane** (`Row`): sidebar channel list, draggable splitter
  handle (`on_pointer`), and growing main pane.
- **Scrolling column of variable-height bubbles** (`Column` + `Scroll_Container`):
  each message bubble is a `Stack` (rounded card background, padded inner
  `Column` with author/time `Row`, wrapped body label measured through
  `measure_styled_text`, `Wrap` row of reaction chips, and an optional pinned
  overlay badge). An Arabic message sets `direction = .Auto` so its rows mirror
  automatically, and the **RTL** button mirrors the entire workspace.
- **Growing multiline composer** (`Row`): grows from 1 line to 5 lines as text
  is added or wrapped, then caps at 5 lines and scrolls internally.

## Run

```sh
./scripts/odin.sh build examples/layout-containers -collection:dagda=. -out:build/layout-containers
./build/layout-containers
```

## Verify and test

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
./build/dagda verify examples/layout-containers
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/layout-containers/tests/e2e_layout_containers.py
```
