# Dropdowns

A dropdown (combo box) shows a current value. Activating it opens a list of options, and choosing one reports the option to the app. Font size, line weight and slide layout are typical uses.

There are two kinds:
- **`.List`** — the person can only pick an option.
- **`.Editable`** — the person can also type a value, such as `14` into a font-size box. The app validates it.

The app owns the options, the selection and the displayed value. Dagda owns only the open list.

## API

Bind a dropdown to an existing control through the borrowed table `sdlhost.App.dropdowns`. Element definitions keep their exact shape and positional compatibility, as for toggle buttons and tooltips.

```odin
sizes: [3]dagda.Dropdown_Option
dropdowns: [1]dagda.Dropdown

// In the host-thread canvas or view builder:
state.sizes = {
	{info = {id = SIZE_10, role = "size.option"}, text = "10"},
	{info = {id = SIZE_12, role = "size.option"}, text = "12"},
	{info = {id = SIZE_96, role = "size.option"}, text = "96", disabled = true},
}
state.dropdowns[0] = {id = SIZE_BUTTON, kind = .List, options = state.sizes[:], selected = SIZE_12}
// ...and the control itself: a .Button whose text is the current value.

app := sdlhost.App{
	// ...
	dropdowns   = state.dropdowns[:],
	on_dropdown = on_dropdown, // proc(user_data, sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result
}
```

### Table fields

- **`kind`**
  - `.List` binds to an ordinary `.Button`.
  - `.Editable` binds to a single-line editable field: a `.Label` that is an editable text target and is not multiline.
  - `.None` (the zero value) leaves the slot unbound. Fixed backing arrays can then clear slots in place; `Object_Id` 0 is a valid ID.
  - An entry whose control does not fit its kind is ignored. For a repeated control ID, the first valid entry wins.
- **`options`**
  - Option IDs are app-owned and must be unique in the frame. They can't match an element, a menu item, or another dropdown's option.
  - Options that break this are dropped when the host resolves the table.
  - `disabled` options are shown dimmed and cannot be chosen.
- **`selected`**
  - The option shown as current, or `nil` when the value isn't one of the options (a mixed selection, or a typed `13.5`).
  - A `selected` that names no kept option resolves to `nil`.
- **`disabled`**
  - The list can't be opened and no option can be chosen, locally or by a driver.
  - A disabled `.List` control also loses `.Activate`, so it is not a Tab stop and a press does nothing.
  - For a disabled `.Editable` dropdown, only the list is disabled. Remove the field from the editable targets if it shouldn't take typing either.
- **Resolution**
  - Each rebuild resolves the table onto `Frame.dropdowns`.
  - Read it with `dagda.dropdown_of(frame, id)` and `dagda.dropdown_option_of(frame, option_id)`.
  - If resolution fails, the rebuild fails and no dropdown survives.

### `App.on_dropdown`

`App.on_dropdown(user_data, choice) -> Dropdown_Result` runs on the host thread. During the call, `current_action_origin()` is `.Local` or `.Driver`. `choice.kind` is one of:

- **`.Option`** — `option_id` was chosen.
  - Accepted: the list closes.
  - Refused: the list stays open.
- **`.Text`** — Enter in an `.Editable` field. `text` is the field's current text, borrowed for the call.
  - Accepted: an open list closes.
  - Refused: the field keeps text focus and its text. The app may also restore its draft.
- **`.Revert`** — Escape in an `.Editable` field with the list closed. Restore the field to the current value.

After every local choice the host rebuilds, whatever the result, so a normalised (`130` → `130%`) or restored value shows at once.

The typed draft is ordinary field text: `on_commit` sees each keystroke. Apply it to the document only when `.Text` is accepted. Leaving the field sends nothing.

## Input

### Opening

- A `.List` control opens on:
  - a primary press anywhere on it
  - Space, Enter, Alt+Down or F4 while it has keyboard focus
- An `.Editable` control opens on:
  - a press on its chevron (the right end of the field; elsewhere the press places the caret)
  - Alt+Down or F4 while the field has text focus

### While the list is open

| Key or pointer | Effect |
| --- | --- |
| Up / Down | Move the highlight; disabled options are skipped and the list does not wrap |
| PageUp / PageDown | Move a page |
| Home / End | Go to the first or last option. In an `.Editable` field they move the caret instead |
| Enter | Choose the highlighted option. In an `.Editable` field with nothing highlighted, submit the typed text |
| Escape, Tab, Alt+Up, Alt+Down, F4 | Close without choosing |
| Pointer motion | Highlight the option under the pointer |
| Press on an option | Choose it |
| Press on the control, or anywhere else | Close; the press does not reach what is under it, and its release is swallowed |
| Wheel over the list | Scroll |
| Window loses focus | Close |

- **Other keys:** swallowed, including menu shortcuts and app keys. The exception is an `.Editable` dropdown's own focused field: it keeps its editing keys and typing.
- **Typing in the field:** a typed character clears the highlight, so Enter then submits the text.
- **Long lists:** a list taller than the space below the control opens above it when there is more room there, and scrolls when it still doesn't fit.

### With the list closed

In a focused `.Editable` field:
- Enter submits the text (`.Text`).
- Escape asks for a revert (`.Revert`).

### Precedence

1. **An active IME composition.** Alt+Down, Enter and Escape go to the composition, and its updates and final commit reach the composing field exactly once.
2. **An open dropdown list.**
3. **Menus.** A menu popup and a dropdown list are never open together: opening a list closes a menu, and while a list is open, F10 and Alt+letter are swallowed.
4. **Text editing, Tab traversal, buttons, then `App.on_key`.**

Tooltips are hidden while a list is open.

## Focus

Choosing and cancelling never move keyboard focus or end the focused text session (caret, selection, preedit). Focus is wherever the open left it:

- **Keyboard opening:** focus is already on the control. After Escape, Enter reopens the list.
- **Pointer opening:** an opening press focuses the control, so the keyboard returns to it when the list closes.
  - A `.List` control takes keyboard focus. Any focused text field blurs, and a previously focused button loses focus.
  - An `.Editable` chevron press gives its field text focus.
- **Exception:** when a text field is focused and `App.keep_text_focus_on_press` returns true for that press, the field keeps focus, caret, selection and preedit. Toolbars over a document normally do this, so the person can pick a size without losing their place.

## Local and driver paths

The open list, highlight and scroll position are the person's presentation state, local to the window.

**Drivers** (`--socket`):
- Choose by option ID: `invoke <option id> activate` calls `on_dropdown` with `.Option` and origin `.Driver`.
- A driver choice never opens, closes or scrolls the person's list, and never moves focus. If the list is open, it stays open and its highlight follows its option ID through the rebuild.
- A `.List` control offers no driver action. `invoke` on it, on a disabled option, or on an option of a disabled dropdown replies `Unsupported_Action`.
- A driver submits a typed value through the field's own advertised edits, when the app offers them.

## Selection and live bindings

Refresh options, `selected` and `disabled` in the builder, as for every borrowed table. Across a rebuild:

- **The highlight** follows its option ID. It clears if that option is removed or disabled.
- **The open list** closes if its control leaves the frame, loses its dropdown entry, or becomes disabled.
- **Anchoring and selection** follow the rebuilt frame: the list stays anchored to the control's current bounds, and the selected mark follows `selected`.

## Inspect and accessibility semantics

`inspect` adds to each dropdown control:

```json
"dropdown":{"kind":"list","expanded":false,"enabled":true,"selected":101}
```

- `selected` is an option ID or `null`.
- The value is the element's own `text`.
- A `.List` control reports `"actions":[]`.

Every option is listed as its own element, whether or not the list is open:
- **Role and text:** the option's own.
- **Kind:** `button` when it can be chosen, `label` when not.
- **Bounds:** its row while open and scrolled into view, otherwise zero.
- **State:** `"option":{"dropdown":<control id>,"selected":true|false}`.

Options are window overlays, not Tab stops. `hit-test` finds an open row exactly as a press would.

### What main has

Main has no platform accessibility bridge: no AT-SPI, UI Automation or NSAccessibility code. What exists is a semantic surface that a bridge or test reads:
- the resolved frame (role, text, bounds, actions)
- `dagda.accessible_name` and `dagda.accessible_description`
- the state adapters `toggle_state_of`, `tooltip_of`, and now `dropdown_of` and `dropdown_option_of`
- driver `inspect`

### Mapping for an adapter

**The control** is a combo box:

| Property | Source |
| --- | --- |
| Name | `accessible_name`, from a tooltip or label |
| Value | The element text |
| Editable | `kind == .Editable` |
| Expanded | `entry.expanded` |
| Enabled | `!entry.disabled` |

**Its options** are a list (list box) of list items, each with:
- the option's text as its name
- `selected` from `dropdown_option_of`
- enabled when it can be chosen

**Recommended actions:** "expand"/"collapse" open the person's list; "select" on an option is the driver path.

**Visibility:** options are offscreen while collapsed. They are not focusable: focus stays on the control, and the highlight is the active descendant.

## Example and acceptance test

See [examples/toolbar-dropdowns](../examples/toolbar-dropdowns/):
- a `.List` font size with a disabled 96
- an `.Editable` zoom that accepts 10–400
- a Lock button that disables the size dropdown
- a document field with `keep_text_focus_on_press`

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
```

The unit tests are in `dagda/sdlhost/dropdown_test.odin`, including 1x/2x software-surface rendering and allocation failure.

## Not included

- Type-ahead (jumping to an option by its first letter).
- A live-preview callback while browsing.
- Committing typed text when focus leaves the field.
- Room for the chevron in an `.Editable` field: it is painted over the field's right end, so size the field with room for it.
