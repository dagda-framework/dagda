# Component Kit

`dagda/controls` provides a standard, skin-driven component kit whose visuals
come solely from `controls.Tokens` (colours, radii, spacing, shadows, type,
and bundled icons from `dagda/icons`). Every component uses stable
`dagda.Object_Id`s, dotted driver roles, accessibility roles (`add_a11y`),
and full keyboard operation.

Run the showcase app and its end-to-end test:

```sh
./scripts/odin.sh build examples/kit -collection:dagda=. -out:build/kit
./build/kit
SDL_VIDEODRIVER=dummy python3 examples/kit/tests/e2e_kit.py
```

`controls.attach(&ui, &app)` preserves and merges any app-supplied
`App.field_styles` and `App.scroll_containers` alongside kit-managed entries,
copying the app's slices at `attach()` and again on each `ui_end()`. Update
those app-owned tables before `ui_end()` (and re-call `attach()` if you point
an `App` field at a new slice) so changes take effect on the same frame.

## Components

### Dialog (`dagda/controls/dialog.odin`)

- **Modal and non-modal:** `dialog_begin(ui, info, title, size, modal = true, origin = nil)`.
  Modal dialogs paint a dimmed scrim (`t.scrim`) and open a `.Modal` focus
  scope that traps Tab, moves focus to the default button, ignores outside
  clicks, and restores focus to the trigger when the dialog closes.
  Non-modal dialogs omit the scrim, open a `.Group` scope, and can use
  `Dialog_State` (`dialog_open` / `dialog_close`) to restore focus to the
  trigger on close.
- **Structure & keys:** Title heading (`.Heading` level 2), body rect, hairline
  separator, and pinned footer buttons laid out right to left via
  `dialog_button(..., is_default, is_cancel)`. `Return` activates the default
  button; `Escape` dismisses.
- **Accessibility:** `.Dialog` on the panel, `.Heading` on the title, `.Button`
  on footer actions.

### Select and Combobox (`dagda/controls/select.odin`)

- **Select:** `select_trigger` + `select_popup` (or `select`) paint a trigger
  button and floating option list placed with `dagda.popover_place`. Supports
  `Up`/`Down`/`Home`/`End`/`PageUp`/`PageDown`/`Enter`/`Escape`, skips disabled
  options, shows a skin-tinted `icons.Icon.Check` indicator on the selected
  row, and restores focus to the trigger on close.
- **Combobox:** `combobox_trigger` + `combobox_popup` (or `combobox`) pair an
  editable filter field with `dagda.fuzzy_score` matching and a virtualized
  `dagda.Scroll_Container` + `dagda.Virtual_List_Spec` so lists of 1,000+
  options emit only the visible slice per frame. Reopening after picking an
  item shows all options (with the picked item highlighted and scrolled into
  view), while reopening with a typed filter query keeps filtering against that
  query. Wire `controls.COMBOBOX_KEYMAP`
  and `controls.combobox_actions()` with a `"combobox"` `Key_Context` on the
  input ID so `Up`/`Down`/`PageUp`/`PageDown`/`Enter`/`Escape` work while
  typing in the filter input, and forward unhandled actions to
  `controls.dialog_action(&ui, inv)` so `Enter` and `Escape` reach an open
  dialog once the popup is closed.
- **Accessibility:** `.Combo_Box` on the trigger/input, `.List` on the popup,
  `.List_Item` on each option.

### Toast (`dagda/controls/toast.odin`)

- **Stacking, corners & ID range:** `toast_init(&stack, id_base, corner)`
  supports `.Bottom_Right`, `.Bottom_Left`, `.Top_Right`, and `.Top_Left`,
  stacking up to `max_visible` banners (default `TOAST_DEFAULT_MAX_VISIBLE = 4`,
  capped at `TOAST_MAX = 8`) with tone stripes and icons (`.Info`, `.Success`,
  `.Warning`, `.Danger`). `Toast_Stack` reserves a bounded ID range of
  `TOAST_ID_SLOTS` (64) sequential IDs `[id_base, id_base + 64)` and cycles
  through unused slots so long-running apps never collide with neighboring
  control IDs. When full, the oldest non-hovered toast is evicted first. Call
  `controls.toasts(ui, &stack)` before modal dialogs so modal scrims dim and
  cover toasts cleanly alongside the modal focus trap.
- **Deterministic timers & hover pause:** `toast_push` schedules auto-dismissal
  on the host clock (`sdlhost.set_timer` / `sdlhost.host_now_ms`), so
  `--clock driven` tests advance timeouts deterministically via `clock-advance`.
  Forward `App.on_hover_change` to `toast_hover(&stack, change)` to pause the
  countdown while the pointer is over a toast and resume with the remaining
  time on leave.
- **Accessibility:** `.Status` for info/success toasts and `.Alert` for
  warning/danger toasts, with full accessible message text.

### Split View (`dagda/controls/split_view.odin`)

- **Draggable min/max divider:** `split_view_init` + `split_view` split a
  rectangle horizontally (`.Horizontal`) or vertically (`.Vertical`) while
  preserving the primary pane's size across rebuilds and window resizes,
  clamped to `[min_first, max_first]` and respecting `min_second`.
- **Interaction & affordance:** `split_view_pointer` handles press/drag/release,
  `split_view_hover` lights up the hairline and centered grip handle on hover,
  `split_view_cursor` supplies `.Resize_EW` / `.Resize_NS`, and
  `split_view_key` resizes with arrows (`Shift` for 4x step), `Home`, and
  `End` when focused.
- **Accessibility:** `.Splitter` on the divider with a stable accessible name
  (`"Split view divider"`).

### Sidebar (`dagda/controls/sidebar.odin`)

- **Collapsible sections & rows:** `sidebar_begin`, `sidebar_section`,
  `sidebar_row`, and `sidebar_end` render a skin-driven navigation rail with
  `Chevron_Down` / `Chevron_Right` icons from `dagda/icons`, optional row icons
  and trailing badges, and an active leading accent indicator on the selected
  row.
- **Keyboard & driver:** Runs in a vertical `.Toolbar` focus scope (one Tab
  stop, `Up`/`Down`/`Home`/`End` navigation). Section headers report
  `.Row_Expanded` on click or `Left`/`Right`; rows report `.Row_Selected`.
- **Accessibility:** `.Navigation` on the sidebar, `.Button` on collapsible
  section headers (including expanded/collapsed state in their accessible name),
  `.List_Item` on rows.
