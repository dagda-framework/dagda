# Virtualized Outline (`examples/virtual-list`)

Demonstrates `dagda.Scroll_Container` and virtualized list rendering for a
10,000-row outline (`#154`).

- Only visible rows (plus 1 row of overscan on each side) are built per frame
  via `sdlhost.scroll_visible_rows`, keeping stable row `Object_Id`s
  (`1000 + row_index`; row 9,000 is `10000`).
- Wheel and trackpad input scrolls smoothly; scrollbars render and drag in the
  container viewport; arrow keys / PageUp / PageDown / Home / End move selection
  and keep the selected row visible via `sdlhost.scroll_into_view`.
- Drivers can inspect scroll state (`{"op":"scroll"}`), set offsets
  (`{"op":"scroll-set","id":100,"y":...}`), and reveal any row by stable ID
  (`{"op":"scroll-into-view","id":10000}`) or index
  (`{"op":"scroll-into-view","container":100,"row":9000}`) before invoking it.

## Run

```bash
./scripts/odin.sh run examples/virtual-list -collection:dagda=.
python3 examples/virtual-list/tests/e2e_virtual_list.py
```
