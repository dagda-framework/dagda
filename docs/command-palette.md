# Command palette and shortcut sheet

Two keyboard surfaces built from the same data as [keymaps](keymaps.md)
(#246):

- the **command palette** lets a person search the app's actions by name
  and run one;
- the **shortcut sheet** lists every action with the key that runs it right
  now.

Both list the actions in `App.actions`, the standard actions that menu items
claim, and the bindings active for the current focus. An action chosen in
either one runs through `App.on_action` with `source = .Palette`, as if its
key had been pressed.

[`examples/command-palette`](../examples/command-palette/main.odin) is a
slide deck that uses both.

## Turning them on

```odin
app.info = {
	{name = "slide.delete", category = "Slide", reason = "A deck needs one slide"},
	{name = "app.publish", category = "File"},
}
app.modes = {
	{prefix = ":", label = "Go to slide", action = "slide.go"},
	{prefix = ">", label = "Commands", commands = true},
}
sdlhost.run({
	...,
	actions         = app.actions[:],
	on_action       = on_action,
	command_palette = {enabled = true, modes = app.modes[:], rows = slide_rows, info = app.info[:]},
})
```

Both are off unless `enabled` is set. They open with two host actions:

| action | default keys | opens |
| --- | --- | --- |
| `dagda.show_palette` | Primary+Shift+P | the command palette |
| `dagda.show_keymap` | Primary+/ | the shortcut sheet |

These are standard-layer bindings, so they work inside a focused text field.
An app or user keymap can rebind them or unbind them with `null`:

```json
{"keys": "primary-k", "action": "dagda.show_palette"},
{"keys": "shift-slash", "action": "dagda.show_keymap", "context": "outline"}
```

The second binding is `?`, active only while the outline has focus, so it
never reaches a text field. Menu items and other controls can open either
surface through `App.action_controls`; their rows show the binding.

The tables are borrowed for the run, like the other `App` tables.

`Palette_Action_Info` adds optional details to an action in `App.actions`:

- `reason`: why the action is disabled, shown after its label;
- `category`: the sheet group it goes in.

`dagda.Named_Action` itself is unchanged.

## The command palette

The palette is a list under a search field.

- **Search.** Typing filters the list. Each word of the query must appear in
  order, though not necessarily together, in an action's label or name. The
  words can come in any order, so `up move` finds *Move Up*. Matches at the
  start of a word, and letters next to each other, rank higher.
- **Order.** With no query, recently run actions come first, most recent at
  the top. With a query, ties also go to recent actions.
- **Bindings.** Each row shows the binding that would run the action now.
- **Disabled actions** are greyed out with their reason. The highlight skips
  them, and they cannot run.
- **Keys:**
  - Up and Down move the highlight; PageUp, PageDown, Home and End jump.
  - Enter runs the highlighted row.
  - Escape closes the palette.
  - Backspace deletes a character; Primary+Backspace or Alt+Backspace
    deletes a word.
  - Primary+V pastes one line.
- **Pointer.** A click on a row runs it. A click outside the palette closes
  it.

The palette never moves focus. While it is open, the focused field keeps its
caret, selection and focus path, and the window stays behind a dimmed scrim.
The action then runs in the same context it was chosen in. For example, Bold
applies to the selection the person had before opening the palette.

### Modes

A **mode** is a query prefix that supplies its own rows. When the query
starts with a mode's `prefix`, the host calls `rows` with the text after the
prefix:

```odin
slide_rows :: proc(data: rawptr, mode: sdlhost.Palette_Mode, query: string) -> []sdlhost.Palette_Row {
	// rows whose number or title matches query, each with arg = its number
}
```

- **Choosing a row** runs the mode's `action` with the row's `arg`, for
  example `slide.go` with `"3"`.
- **Order.** Rows appear in the order the app returns them; the host does
  not filter them.
- **Disabled rows.** A row with `disabled` set is greyed out with its
  `reason`.
- **`commands = true`** makes a mode that lists the commands, filtered by the
  rest of the query (the `>` mode above).
- **Hint.** While a mode is active, its `label` is the field's hint.

**Lifetimes.** The rows slice and its strings must stay valid until the next
`rows` call or until the palette closes. The `query` argument points into
the palette's own buffer, so a row may use it directly; for example, a "new
note" mode can return the query as its label and arg. Before closing the
palette and calling `on_action`, the host copies the chosen row's action and
arg, so `inv.arg` is valid for the whole call. That holds even if
`on_action` opens the palette again.

## The shortcut sheet

The sheet lists every known action under group headings:

1. the group named by `Palette_Action_Info.category`;
2. otherwise, the title of the menu that holds an item mapped to the action.
   For a standard action, that is the item that claims it;
3. otherwise, *Other*. The two host actions are under *Help*.

Each row shows the binding active for the current focus. Search matches key
labels too, so `ctrl+k` finds every Ctrl+K sequence. The sheet marks:

- **sequences**, such as Ctrl+K Ctrl+A;
- **conflicts**, with a dot before the keys:
  - an action whose keys also belong to another action that applies here
    reads "also bound to *Save*";
  - an action whose keys another action takes here reads "Ctrl+S runs
    *Publish*" and shows no keys of its own.

The sheet updates while it is open: a change to the user keymap file, or a
rebuild that enables or disables an action, shows at once. Enter
runs the highlighted row here too.

Pressing the key for the other surface switches to it. Pressing the key for
the open surface closes it.

## IME and modal input

While the palette or sheet is open:

- it takes every key, all typed text and the pointer;
- Tab does not move focus, and nothing under it is hovered or pressed.

The search field accepts IME input:

- the preedit is drawn underlined at the end of the query;
- the composition owns Enter, Escape and the arrows;
- committed text joins the query.

Queries are UTF-8, up to 256 bytes, and are always cut at a character
boundary.

**KeyTip hints ([#245](keytips.md)).** While the palette is open, the hint
layer cannot open or type behind it. This holds by Alt-tap, Ctrl+F2 or the
driver's `hint-type`, including while the search field is composing.
Opening the palette while hints are up ends them, whether it opens by its
key, by the driver or from a KeyTip. A palette key pressed during hint mode
leaves hint mode and opens the palette. Hints do not come back when the
palette closes.

**Scoped keys ([#251](keymaps.md)).** A scoped Tab or Ctrl+Enter binding
does not run while the palette is open, because the palette takes those keys
first.

An IME composition in an app field blocks both surfaces from opening, as
it blocks every binding. Driver changes are refused with `Composing` while a
composition is live, whether it is in an app field or in the search field.

## Driver

```sh
dagda-client SOCKET raw '{"op":"palette"}'
dagda-client SOCKET raw '{"op":"palette-set","surface":"commands","query":"add sl"}'
dagda-client SOCKET raw '{"op":"palette-set","run":true}'
dagda-client SOCKET raw '{"op":"palette-set","surface":"commands","query":":3","run":true}'
dagda-client SOCKET raw '{"op":"palette-set","surface":"closed"}'
```

`palette` (Read) returns:

- `surface`: `"closed"`, `"commands"` or `"keymap"`;
- `query`, `preedit` and `mode` (the active prefix, or `null`);
- `highlight`;
- `rows`. Each row has:
  - `kind`: `"action"`, `"mode"` or `"group"`;
  - `label` and `action`, plus `arg` when it has one;
  - `enabled`, and `reason` when it has one;
  - `detail`, for a conflict;
  - for actions: `keys`, `group`, `recent`, `chord` and `conflict`.

`palette-set` (Mutate) applies its fields in this order:

1. `surface` opens a surface or closes the palette;
2. `query` replaces the search text;
3. `highlight` moves the highlight to a row index;
4. `run` runs the highlighted row (`true`) or the row at that index.

It replies with the state afterwards. After a run, `ran` names the action
and arg that ran. The action is called with `origin = .Driver`.

`palette-set` can fail with these errors:

| error | when |
| --- | --- |
| `Palette_Disabled` | the app has not turned the palette on |
| `Composing` | an IME composition is live |
| `Palette_Closed` | the palette is not open |
| `Invalid_Surface` | `surface` is not one of the values above |
| `Invalid_Query` | `query` is not a string |
| `Invalid_Row` | `highlight` or `run` is not a row index |
| `No_Row` | the row does not exist, or is a group heading |
| `Row_Disabled` | the row is disabled |

An inspect-only token, such as the one `--auth-token-file` writes, can use
`palette` but gets `Permission_Denied` from `palette-set`.

`{"op":"actions"}` lists the two host actions while the palette is on, and
`perform` can run them.

## Accessibility

The palette is part of the shared accessibility model:

- a **menu** named *Command Palette* or *Keyboard Shortcuts*;
- a **single-line text field** whose value is the query;
- one **menu item** per row. Its value is the binding, or the reason when
  the row is disabled;
- a **heading** for each sheet group.

**Identity.** These nodes have node kinds of their own (`Palette`,
`Palette_Field` and `Palette_Row`), not the app's `Element` kind. An app
element can therefore never pass for one of them, whatever its
`Object_Id`.

A row's id is a hash of what it runs and shows: its kind, action, arg and
label. It is not the row's position. Typing that filters or reorders the
list does not change the row's id. When a row is filtered out, its id goes
with it, so a request queued against it is refused as gone. Nothing else
runs in its place.

**Focus and presses.** Assistive focus follows the highlighted row.
Focusing a row moves the highlight to it. Pressing a row runs it, as Enter
does.

**Modal.** While the palette is open, the host refuses assistive focus,
press, value and selection requests on app nodes, and records the refusal
in the trace as `modal`:

- the shared model refuses them on macOS;
- the AT-SPI adapter refuses them on Linux;
- the UI Automation adapter refuses them on Windows.

## Limits

- Only the macOS adapter reads the shared model, so only macOS exposes the
  palette's nodes. The Linux (AT-SPI) and Windows (UI Automation) adapters
  do not show them yet, though they do keep the palette modal. Keyboard,
  IME and driver use work on every platform.
- Inside the palette, only single-keystroke bindings open or switch
  surfaces. A sequence bound to `dagda.show_palette` opens it, but pressing
  that sequence again while it is open does not close it.
- The caret is always at the end of the query; Left and Right do not move
  it.
- Recently used actions are kept for the run only, up to eight.

## Tests

- `dagda/fuzzy_test.odin`: matching and ranking.
- `dagda/sdlhost/command_palette_test.odin`, through the host's real key,
  text, mouse, driver and accessibility paths:
  - focus kept;
  - recent ordering;
  - IME in a field and in the search field, including driver refusals;
  - UTF-8 cuts;
  - modes with args that outlive the query;
  - the sheet's groups, sequences, conflicts and live reload;
  - driver ops and their access classes;
  - accessibility nodes;
  - the modal refusal, including an app control whose id collides with a
    palette id;
  - a queued press that survives a filter change, reaching its own row or
    none;
  - pixels in the dark and light chrome.
- `examples/command-palette/tests/e2e_command_palette.py`: the real app
  driven with `--control-stdin` and `dagda-client`, on the dummy and
  offscreen backends, including an inspect-only token.
- `examples/command-palette/tests/atspi_modal_test.py`: real AT-SPI requests,
  in an isolated D-Bus session, refused while the palette is open.
- `dagda/sdlhost/a11y_windows_test.odin`: UI Automation requests refused
  while the palette is open.
