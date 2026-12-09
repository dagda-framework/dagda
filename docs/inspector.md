# The in-window inspector (#184)

Point at an element in the running window to see what it is: its object ID,
role, kind, text, declared and drawn bounds, style, focus state, and the
source line that declared it.

![The inspector over examples/paragraph-interleaving, the writer field selected](inspector.png)

## Turning it on (development only)

The inspector is compiled in only with `-define:DAGDA_INSPECTOR=true`. Add
`-define:DAGDA_SOURCE_LOCATIONS=true` as well to see source lines (see
[source-locations.md](source-locations.md)):

```sh
./scripts/odin.sh build examples/paragraph-interleaving -collection:dagda=. \
  -define:DAGDA_INSPECTOR=true -define:DAGDA_SOURCE_LOCATIONS=true -out:build/pi-dev
./build/pi-dev
```

A release build (no define) has no inspector:

- the host carries no state for it (a zero-sized struct);
- the shortcut reaches the app as before;
- the `inspector` driver ops are not registered;
- none of its code or panel text is in the binary. CI checks this on
  `examples/paragraph-interleaving`.

## Using it

**Opening and closing.** **Primary+Shift+I** (Ctrl+Shift+I on Linux and Windows, Cmd+Shift+I on
macOS) opens it in picking mode, and so does the driver (below). In an
inspector build the shortcut belongs to the inspector, not the app.

**Picking.**

- The element under the pointer is outlined (blue) at its drawn bounds.
- A click selects it (pink outline). The panel then describes it, placed
  where it covers as little of the element as it can.
- Before anything is selected, the panel describes the hovered element.
- A pick is a pointer hit (`dagda.hit_test`): window chrome first, then the
  topmost element whose rotated shape contains the point, inside its zoom
  and scroll clips. So the inspector always names what a click there would
  reach. For example, the transparent corner of a rotated element's
  bounding box picks what is below it.
- `Frame` and `Handle` decorations, which hit-testing passes through, are
  picked only where nothing else is hit, on their own rotated shape.

**Closing.** **Escape** or the shortcut closes it.

The panel's rows:

| Row | Shows |
| --- | --- |
| `id`, `role` | the stable object ID and role, as `inspect` reports them |
| `kind` | element kind, plus `editable`, `multiline`, `host chrome` (menus) and `activates` where they apply |
| `text` | the element's text, up to 40 characters, with line breaks shown as ⏎ |
| `declared` | the bounds the app declared: canvas coordinates on a canvas |
| `window` | on a canvas, the same bounds in logical window coordinates |
| `drawn` | where it is painted: bounds ∩ clip ∩ window, as `tree` reports `drawn` |
| `style` | explicit label style (align, size, colour, box), button style, drop shadow (offset, blur, spread, colour), font family and styled runs, or `default` |
| `focus` | `keyboard focus`, `editing, caret N` or `editing, selection A-B`, or `none` |
| `source` | `file:line:column` of the declaration, the path from the repository root |

## Input stays out of the app while picking

While the inspector is open, the following go to the inspector and never to
the app:

- pointer presses, releases and moves;
- wheel and pinch;
- keys, text and IME events;
- file drops.

So a pick does not click, focus, hover or type into what it points at. The
caret keeps blinking in a field that has editing focus, so you can see the
focus is untouched. Window events (resize, focus, theme) are handled as usual.

What happens when it closes:

- the app's keyboard focus, text-editing focus, caret and selection are as
  they were;
- OS text input restarts on the focused field, if that field is still there
  and still focused;
- Shift state is re-read from the keyboard;
- the pointer's hover is re-delivered where the pointer now is;
- the key that closed it does not reach the app on release.

**IME compositions are never discarded.** The inspector does not open over a
live composition:

- the shortcut then reaches the app unchanged (as in a release build), and
  `inspector-set` is refused with `Busy_Composing`;
- the composition finishes as usual, once, and the inspector opens after.

While the inspector is open no composition can start, because OS text input
is stopped.

## Driver ops

Registered only in inspector builds, for single- and multi-window apps:

| Request | Access | Reply |
| --- | --- | --- |
| `{"op":"inspector"}` | Read | `{"ok":true,"open":B,"hover":E\|null,"selected":E\|null}` |
| `{"op":"inspector-set","open":true\|false}` | Mutate | the same state |
| `{"op":"inspector-set","select":ID}` | Mutate | the same state; opens the inspector and selects `ID` |

`E` is the element as `inspect` reports it, with `source` when recorded, plus:

- `"drawn"`: where it is painted;
- `"panel"`: an object of the panel's rows, exactly as shown, e.g.
  `"source":"examples/paragraph-interleaving/main.odin:87:26"`.

`inspector-set` changes only the inspector, never the app, and checks the
whole request before changing anything. Errors:

| Error | When |
| --- | --- |
| `Malformed_Request` | `open` is not a boolean; `select` is not an unsigned integer; neither key is given; or `select` is combined with `"open":false` |
| `Unknown_Object` | no element has the selected ID |
| `Busy_Composing` | an IME composition is live |

## Example and test

`examples/paragraph-interleaving` records the source line of every element in
a source-location build.
`examples/paragraph-interleaving/tests/inspector/inspector.json` plays the whole
flow through real injected input:

1. Focus the writer field.
2. Open the inspector with the shortcut.
3. Hover the heading.
4. Select the field. The panel and driver report `main.odin:LINE:COLUMN`
   and `editing, caret 14`.
5. Click, type, press Backspace and select-all while picking; nothing changes
   in the app.
6. Close with Escape, then type into the field at its caret.
7. Check refusal over a live Korean composition, by shortcut and driver.
   The composition's final text lands once.
8. Check a malformed request changes nothing.
9. Select through the driver, then close with the shortcut.
10. Type again: text input has restarted on the field.

It is not in a `tests/scripts` directory: `dagda verify` would otherwise play
it in its own build, which has no inspector. `tests/scripts/run_scripts.py`
builds it as `paragraph-inspector` (with both defines). Before playing, it fills the expected line and column in from the
fields' actual declaration in `main.odin`. It runs on Linux (dummy and
offscreen), macOS and Windows in CI.

`dagda/sdlhost/inspector_test.odin` covers:

- picking and selection;
- `Frame` pass-through;
- agreement with `dagda.hit_test` on overlapping rotated elements;
- input isolation, and the panel rows, with the source line taken from
  `#location`;
- Escape and key-release handling;
- composition refusal by shortcut and driver, followed by a single final;
- text-input restart only for a live, focused field;
- driver validation;
- the compiled-out build.

CI runs the whole host suite again in an inspector build on Linux, and the
inspector tests natively on macOS and Windows.

## Limits

- Inspection only: no live editing of style values (#184's optional part).
- One window at a time. In a multi-window app the shortcut works in each
  window, and the driver ops act on the routed window.
- The panel shows the element's own explicit styles, not the computed palette
  colours it inherits.
- A source line appears only for elements the app records (`annotate_*` /
  `declare_*`); others say how to record them.
