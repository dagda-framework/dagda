# Disabled buttons

A disabled button is shown, but it can't be used. Undo with nothing to undo
is a typical example. The button keeps its kind, ID, text and bounds; the app
sets one field instead of swapping the button for a label (#243).

```odin
a.elements = {
	{info = {id = UNDO_ID, role = "edit.undo"}, kind = .Button, text = "Undo", disabled = a.items == 0},
	{info = {id = ADD_ID, role = "doc.add"}, kind = .Button, text = "Add item"},
}
```

`dagda.Element.disabled` (flow views) and `dagda.Canvas_Element.disabled`
(canvases, including layout and zoom) work the same way. Only `.Button`
elements can be disabled; the field is ignored on other kinds. Re-enabling is
the same field set back to `false` on a later rebuild.

[`examples/disabled-buttons`](../examples/disabled-buttons/main.odin) is a
small toolbar whose Undo and Redo are disabled while there is nothing to undo
or redo.

## What a disabled button does

The resolved element has `disabled = true` and no actions. Every path that
activates a button refuses it, without calling `handle` or `on_action`:

| Input | Disabled button |
| --- | --- |
| Pointer press | Ignored completely. The host doesn't blur a focused field, the IME preedit is unchanged, `App.on_pointer` gets no gesture, and the button shows no press. |
| Hover | Shows no hover fill. `on_hover` and `pointer_shape` get `has_target = false`, as over empty space. |
| Tab / Shift+Tab | Skipped. Toolbar arrow keys skip it too. |
| Space / Enter | Do nothing: it can't hold keyboard focus. |
| Driver `invoke` | Replies `{"ok":false,"error":"Unsupported_Action"}`, like a disabled menu item or dropdown option. |
| Assistive press | Refused. |

A disabled button still blocks the pointer. `dagda.hit_test`, driver `inspect`
and `hit-test` all find it, so a click on it never reaches an element beneath
it. Its tooltip, if it has one, still shows.

### Disabled while in use

A button often disables itself: the last Undo leaves nothing to undo.

- **Keyboard focus.** A focused button loses focus when it is disabled. The
  next Tab or Shift+Tab continues from its place, not from the start. Focus
  doesn't come back on its own when the button is enabled again.
- **Space held down.** The pending press is dropped, so releasing Space
  activates nothing.
- **Pointer held down.** The press stops showing at once. If the app's
  `on_pointer` took the gesture while the button was enabled, it still gets
  the Move and Release events. The host never activates the button on that
  release, even if it is enabled again first.

## Appearance

A disabled button never shows hover or pressed fills. Each of its colours is
taken from the first of these that is set:

| Part | 1 | 2 | 3 | 4 |
| --- | --- | --- | --- | --- |
| fill | `Button_Style.disabled_fill` | the style's `fill` (ordinary buttons only) | `Palette.button_disabled_fill` | the host's inert fill |
| border | `Button_Style.disabled_border` | the style's `border` (ordinary buttons only) | `Palette.button_disabled_border` | the host's inert border |
| text | `Button_Style.disabled_text` | | `Palette.button_disabled_text` | the host's inert text |

So a styled toolbar button keeps its face (a transparent one stays
transparent) and only its text dims. An unstyled button, or a disabled
dropdown or colour picker trigger, uses the inert colours. A trigger's
chevron uses the disabled text colour. The inert colours follow the system
appearance (light or dark) and the app's palette; see
[Host chrome](host-chrome.md). A toggle button keeps its On or Mixed bar, drawn
in the disabled text colour.

```odin
styles := [?]dagda.Button_Style_Entry{
	{id = REDO_ID, style = {fill = dagda.Color{30, 90, 60, 255}, disabled_fill = dagda.Color{60, 60, 60, 255}}},
}
```

A style that sets only `disabled_*` colours changes nothing while the button
is enabled.

## Driver and accessibility

`inspect` adds `"disabled":true` to a disabled button, with `"actions":[]`.
Enabled buttons don't have the key, so existing output is unchanged:

```json
{"id":2,"role":"edit.undo","kind":"button","text":"Undo","bounds":{...},"disabled":true,"actions":[]}
```

A disabled dropdown or colour picker trigger also reports `"enabled":false`
in its `dropdown` or `color_picker` object. A disabled toggle still reports
its `toggle` state.

Assistive technologies see the button with its usual role and name, marked
disabled: not enabled, sensitive, focusable or pressable. A disabled toggle
stays checked or mixed. On Linux, AT-SPI clients get `StateChanged` for
`enabled` and `sensitive` when the button changes. On Windows, UI Automation
reports the `IsEnabled` change.

## Core-only apps

`dagda.resolve`, `resolve_canvas` and the layout resolvers mark disabled
buttons themselves. `dagda.invoke` and `dagda.click` then reply
`.Unsupported_Action` without calling the handler, with or without sdlhost.

## Limits

- A right press on a disabled button still opens a context menu, if the app
  has one for it.
- A keyboard shortcut bound to a named action still runs the action. Disable
  the action itself (see [Keymaps](keymaps.md)) to block that too.
- `dagda/controls` widgets don't take a `disabled` argument yet. Set the
  field on the element they add.

## Tests

- `dagda/disabled_button_test.odin`: resolution on flow, canvas, zoom and
  layout frames.
- `dagda/driver/disabled_test.odin`: inspect output and invoke refusal.
- `dagda/sdlhost/disabled_button_test.odin`: through the host's real key,
  mouse, driver and accessibility paths. It covers focus, Space, held
  presses, IME preedit, hover and gesture callbacks, and pixels with dark and
  light chrome.
- `examples/disabled-buttons/tests/e2e_disabled_buttons.py`: the real app
  driven with `--control-stdin` and `dagda-client`, on the dummy and
  offscreen backends.
