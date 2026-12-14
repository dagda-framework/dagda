# Variable-height virtual list (100,000 rows)

Demonstrates `dagda.Virtual_List_Spec` variable per-row heights, bottom
pinning, prepend anchoring, aligned jump-to-row, driver scroll state, and
palette/token-themed scrollbars (#340):

- 100,000 rows with deterministic random heights (28–124 pt), measured lazily
  only as rows enter the viewport or are jumped to.
- Starts pinned to the bottom (`pin_to_bottom = true`); appending stays at the
  bottom while pinned, and leaves the viewport stationary while scrolled up
  (showing a `New messages` marker that re-pins on click).
- Prepending 50 older rows (`anchor_on_prepend = true`) keeps the first visible
  row at the exact same screen position.
- Jump to any row by stable ID with `top`, `centre` / `center`, or `bottom`
  alignment via `sdlhost.scroll_to_row_id` or driver `scroll-into-view`.
- Scrollbar colours follow `controls.palette_of(controls.tokens(...))` via
  `App.palette`.

## Build and run

```sh
./scripts/odin.sh build examples/variable-virtual-list -collection:dagda=. -out:build/variable-virtual-list
./build/variable-virtual-list                   # 100,000 rows, dark theme
./build/variable-virtual-list --theme light     # light theme tokens
./build/variable-virtual-list --rows 1000       # smaller row count for timing comparison
```

## End-to-end test

```sh
python3 examples/variable-virtual-list/tests/e2e_variable_virtual_list.py
```
