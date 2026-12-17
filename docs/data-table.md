# Data tables

The [file inventory](../examples/data-table/main.odin) displays 100,000 files. Click a column heading to request ascending order, then click it again for descending order. Drag the six-point divider at the right edge of a header to change its width. Double-click the divider to fit its contents. Both axes scroll in the body. The header follows the horizontal offset.

From the repository root, build and exercise the example with the local driver.

```sh
export SDL_VIDEODRIVER=dummy
mkdir -p build
./scripts/odin.sh build examples/data-table -collection:dagda=. -out:build/data-table
./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
python3 examples/data-table/tests/e2e_data_table.py
```

## Model and lifetime

Keep a zero-initialized `controls.Data_Table`, a `controls.Ui`, and the column definitions in your app state. Pass the table's two `containers[:]` to `App.scroll_containers` and a one-element slice of its `info` to `App.data_tables`. For several tables, keep arrays of container descriptors and reports in app state and refresh them after each build. Call `controls.attach` before running the app. Call `controls.table_destroy` and `controls.ui_destroy` after the host returns.

Between `ui_begin` and `ui_end`, call `controls.data_table` with its stable ID, dotted role, bounds, and a `Table_Model`. The row specification uses the [virtual list](../dagda/virtual_list.odin). Supply both `row_id_of` and `row_index_of` and keep them in sync when the order changes. Row IDs, column IDs and the table ID share the app's object namespace. The table derives a cell ID from the row and column IDs with `controls.part_id`.

Each column declares a stable ID, title, alignment and width mode.

- **Fixed** uses the declared width in canvas units.
- **Flex** uses that width as a minimum and shares surplus width equally with the other flexible columns.
- **Fit** measures the title and materialized values on the first build, then keeps the width while scrolling. Increment `Table_Model.data_generation` to measure automatic widths again on the next build. To fit one column, call `controls.table_refit(&table, column_id)` and rebuild. An optional `fit_sample` supplies the widest representative value known to the app, so the width can account for offscreen data. Dragging sets an explicit width. Double-clicking measures the current contents once and stores that width. Dragging and double-clicking respect `min_width` and the flexible column minimum.

The `text` callback receives the app's `row_lookup_data`, stable row and column IDs, and scratch storage. The table copies its result into the UI's frame storage and shortens long text with an ellipsis. The accessible name retains the full value. An optional `build_cell` callback can add decorations or controls over the cell within its content rectangle. The table includes those parts in the body's scroll clip. Give interactive parts their own stable IDs and handle their actions in the app. Size the UI tables and text buffer for the largest viewport your app supports. A failed build sets `ui.overflow`.

## Input and state

Forward activation, pointer, key, hover and focus-change callbacks to `table_activate`, `table_pointer`, `table_key`, `table_hover` and `table_focus_changed`. For a sort event, reorder the app's data, update its reverse lookup, then publish the applied column ID and direction in `table.info`. If the app measures variable row heights, call `sdlhost.scroll_invalidate_all(table.containers[0].id)` when a reorder changes which height belongs at an index. A row activation event carries the app's row ID.

Click a cell to select its row. With `multiple` enabled, Shift extends from the anchor in the current order. Command on macOS or Control on other platforms toggles one row. Up and Down move by row, Home and End move to either end, and Page Up and Page Down move by a viewport of estimated row heights. On macOS, Shift-click adds the range to the selection. On Windows and Linux, Shift-click replaces it and Ctrl+Shift-click adds it. The table has one Tab stop. Shift+arrow extends keyboard selection. On Windows and Linux, Ctrl+arrow moves just the cursor and Ctrl+Space toggles its row. With `cell_cursor` enabled, Left and Right move the outlined cell. Enter focuses the first enabled button, toggle or field built inside the cursor cell. Escape returns focus to the table, and Tab or Shift+Tab continues from the table’s place in the tab order. Space on the cursor cell activates its first enabled toggle through the same handler as a click. Enter on a cell without an interactive part activates the row.

Double-click an editable cell to enter the host's single-line text field. Accept the field's proposed text in `App.text_edit.on_commit`. The inventory accepts each change and binds Enter and Escape in the field's key context to finish editing. Double-clicking a read-only cell activates the row.

Rows use the theme's surface and sheet colours for stripes, hover for the pointed row, selection and selection_text for selected rows, border for grid lines, and focus for the cell cursor. Override individual colours through `ui.tokens.table`.

## Driver and accessibility

`inspect files.table` returns a `table` object with `row_count`, `column_count`, `sort_column`, `sort`, `selected_count` and `selected_ranges`. Each range is an inclusive pair of application row IDs in ascending numeric order, including offscreen IDs. Send `{"op":"inspect","role":"files.table","full_selection":true}` to also receive the complete sorted `selected` array. Inspect `table.header`, `table.row` and `table.cell` for materialized elements. Invoke the header's `activate` action to sort, a cell's to select, or a row's to activate it. Use the body's `scroll-into-view` by stable row ID before invoking an offscreen item.

On macOS, AXTable publishes its header group, columns, materialized rows and selected rows, and full logical dimensions. Each AXRow reports its logical index and selected state. AXCell ranges use zero-based row and column indices.

Windows UI Automation exposes Grid, Table and Selection on the table, SelectionItem on DataItem rows, and GridItem and TableItem on cells. The Header contains the sortable HeaderItems. Grid counts cover the entire model. GetItem returns a provider for a materialized cell and reports element-unavailable for an unrealized row. Header and selection queries return providers from the current snapshot.

Linux AT-SPI Accessible navigation exposes the header group and rows under the table, header items under the group, and cells under their rows. It reports selectable and selected row states. The Linux adapter does not implement the separate AT-SPI Table or TableCell interfaces.
