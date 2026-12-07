# Colour pickers

A colour picker opens from a toolbar control, typically a fill, outline or text colour button. It offers:
- a palette of swatches the app supplies, normally theme colours then standard colours;
- optionally, a **More colours** view with hex, R, G, B and (opt-in) alpha entry.

While the person browses, the app gets live previews. It gets a commit when a colour is chosen, and a cancel when the picker closes without one. The app owns the swatches, the current colour and what a preview does to the document. Dagda owns only the open picker: its highlight, view, draft colour and focused field.

## API

Bind a picker to an existing `.Button` through the borrowed table `sdlhost.App.color_pickers`. Element definitions keep their exact shape and positional compatibility, as for dropdowns, toggle buttons and tooltips.

```odin
swatches: [16]dagda.Color_Swatch
pickers: [1]dagda.Color_Picker

// In the host-thread canvas or view builder:
state.swatches[0] = {info = {id = FILL_ACCENT1, role = "fill.swatch"}, color = {68, 114, 196, 255}, name = "Accent 1"}
// ...
state.pickers[0] = {id = FILL_BUTTON, kind = .Full, swatches = state.swatches[:], value = state.fill, alpha = true}

app := sdlhost.App{
	// ...
	color_pickers = state.pickers[:],
	on_color      = on_color, // proc(user_data, sdlhost.Color_Event) -> sdlhost.Color_Result
}
```

`dagda.Color` is the straight-alpha RGBA8 colour that label styles and graphics already use. `dagda.color_hex` and `dagda.color_parse_hex` format and parse `#RGB`, `#RRGGBB` and `#RRGGBBAA`.

### Table fields

- **`kind`**
  - `.Palette` shows the swatches only.
  - `.Full` adds **More colours…** after the swatches.
  - `.None` (the zero value) leaves the slot unbound. Fixed backing arrays can then clear slots in place; `Object_Id` 0 is a valid ID.
- **The control** must be an ordinary `.Button` that is not also a dropdown. An entry whose control is missing or of another kind is ignored. For a repeated control ID, the first entry wins.
- **`swatches`**
  - Swatch IDs are app-owned, may be 0, and must be unique in the frame. They can't match an element, a menu item, a dropdown option or another swatch. Swatches that break this are dropped.
  - `name` is the swatch's accessible name ("Accent 1", "Dark red"). It is the swatch's text for drivers and adapters.
- **`value`** is the current colour, or `nil` when there is none or the selection mixes colours. The swatch equal to it is marked. The control paints it as a bar under its label.
- **`alpha`** lets More colours edit alpha and enter `#RRGGBBAA`. Without it, colours chosen there are opaque.
- **`disabled`**: the picker can't be opened and no swatch can be committed, locally or by a driver. The control also loses `.Activate`, so it is not a Tab stop and a press does nothing.
- **Resolution**
  - Each rebuild resolves the table onto `Frame.color_pickers`.
  - Read it with `dagda.color_picker_of(frame, id)` and `dagda.color_swatch_of(frame, swatch_id)`.
  - Storage is reserved up front, and every append is checked. If resolution fails, the rebuild fails, no picker survives, and an open picker is cancelled (see below).

### `App.on_color`

`App.on_color(user_data, event) -> Color_Result` runs on the host thread. During the call, `current_action_origin()` is `.Local` or `.Driver`. The host rebuilds after every local event. `event.kind` is one of:

- **`.Preview`**: the person is looking at `event.color`. Show it on the document until the next event. `nil` means "show the committed value again" (for example, the highlight moved to More colours).
  - Previews are sent only when the previewed colour changes. Opening the picker previews nothing.
  - Previews must not enter the undo history.
- **`.Commit`**: the person, or a driver, chose `event.color`. `swatch_id` is set when the colour came from a swatch, and is `nil` from More colours.
  - Return `.Accepted` to close the picker. `.Refused` keeps it open.
  - This is the only event that should change the document's committed colour and its undo history.
- **`.Cancel`**: the picker closed without a commit. Drop any preview and show the committed value. `color` is `nil`.

**Every open ends in exactly one accepted `.Commit` or one `.Cancel`.** That includes closes the person didn't make:
- The window loses focus.
- A rebuild removes or disables the picker, or the control leaves the frame. This covers the app's own rebuilds and driver commands.
- Resolution fails.

When a rebuild closes the picker, the `.Cancel` is delivered once, right after that rebuild completes. The host then rebuilds once more so the dropped preview shows. A rebuild that fails delivers it after the next successful rebuild. An app can therefore keep "preview active" state without a second cleanup path. The `remote` case in `examples/toolbar-colors` covers this: a driver presses Lock mid-preview, and the committed colour and the undo depth are unchanged.

## Input

### Opening

A keyboard-focused picker control opens on Space, Enter, Alt+Down or F4.

A primary press on an enabled picker control opens it and focuses the control, so the keyboard returns there when the picker closes. The one exception is a focused text field that `App.keep_text_focus_on_press` keeps for the press, which toolbars over a document normally do. The field then keeps focus, caret, selection and IME preedit throughout.

### Palette

| Key | Effect |
| --- | --- |
| Arrows | Move over the swatch grid (up to 8 columns). Down from the last row reaches More colours. Movement doesn't wrap. |
| Home / End | First / last swatch |
| Enter / Space | Commit the highlighted swatch, or open More colours |
| Escape, Tab, Alt+Up, F4 | Cancel |

- Opening highlights the swatch equal to the current value. With no current value, the first swatch is highlighted.
- Moving the pointer over a swatch highlights and previews it. A press commits it.

### More colours

| Key | Effect |
| --- | --- |
| Tab / Shift+Tab, Down / Up | Move between Hex, R, G, B, (A), OK and Cancel |
| Left / Right | On a channel: −/+ 1 (with Shift: 16) |
| Page Up / Page Down | On a channel: ±16 |
| Home / End | On a channel: 0 / 255 |
| Digits | Typed into the focused channel |
| Hex digits | Typed into Hex. The draft follows once they form `#RGB`, `#RRGGBB` or `#RRGGBBAA`. |
| Backspace | Delete the last typed digit |
| Enter | Commit the draft (on Hex: the typed hex, if valid). On Cancel: cancel. |
| Space | On OK or Cancel: activate it |
| Escape | Cancel |

- Every change to the draft previews it.
- More colours starts from the highlighted swatch, or from the current value.
- The view shows the committed value beside the draft. Alpha is shown over a checkerboard.
- By pointer, a press focuses a field. A press or drag on a channel track sets it, and OK and Cancel commit or cancel.

### Precedence and IME

While a picker is open:

1. An active IME composition comes first. TEXT_EDITING, TEXT_INPUT and the composition's keys go to the composing field, exactly as for dropdowns and menus.
2. The picker comes next. It consumes the remaining keys and pointer presses. A press outside cancels and doesn't reach what is under it. The release that matches a consumed press is swallowed too.
3. Typed text goes to the picker's Hex or channel field and never reaches a text field. Only ASCII hex digits and digits are taken; anything else is ignored.

More colours starts SDL text input only when no text field already has it running, and stops only what it started. Menus and dropdowns can't open while a picker is open, and opening a picker closes any open menu.

## Focus

The open, every key, commit and cancel leave keyboard and text focus where the open left it. See [Opening](#opening) for how a press focuses the control. After Escape, the keyboard is on the picker control again, so Enter reopens it, or on the kept document field.

## Local and driver paths

- **Local:** the person's popup, highlight, view and draft live in the host window only. They are reported through inspect (`expanded`, `view`, `draft`), not stored in the app.
- **Driver:**
  - A driver commits a colour by invoking `.Activate` on a swatch. `on_color` receives `.Commit` with `swatch_id` and origin `.Driver`.
  - The person's open picker, its highlight and focus are untouched.
  - Swatches of a disabled picker report no actions, so invoking one fails with `Unsupported_Action`.
  - A driver can't preview or enter custom colours. An app that wants that exposes its own command.
- **Live bindings:**
  - The app refreshes swatches, value and enabledness in the builder.
  - An open palette's highlight follows its swatch by ID across rebuilds and reorders, including swatch ID 0. The highlight on More colours is tracked as such, never through an ID.
  - If the highlighted swatch disappears, the highlight clears. If More colours disappears (`.Full` became `.Palette`), the highlight clears too. A More colours view closes, with a `.Cancel`, if it is no longer offered.

## Inspect

The driver frame lists every picker control and every swatch.

On the control:

```json
"color_picker":{"kind":"full","expanded":false,"enabled":true,"alpha":true,"value":"#4472C4FF"}
```

- `value` is `#RRGGBBAA` or `null`.
- While expanded, the control also reports `"view":"palette"|"custom"` and `"draft":"#RRGGBBAA"`.

On each swatch:

```json
"swatch":{"picker":10,"color":"#4472C4FF","selected":true}
```

- A swatch is a `window_overlay` `.Button`, or a `.Label` when its picker is disabled. Its text is its name.
- Its bounds are its cell while its palette is showing and zero otherwise, as for menu items and dropdown options.

## Accessibility

Dagda on `main` has no platform accessibility bridge (no AT-SPI, UIA or NSAccessibility). What it provides is the semantic surface an adapter or the driver reads: role, text, bounds and actions per element, `dagda.accessible_name`/`accessible_description` (tooltips), and the state adapters. A bridge maps a picker as:

| Dagda | Platform role / state |
| --- | --- |
| Picker control | Button with `haspopup` (dialog). Expanded = `expanded`. Value = the current colour as `#RRGGBB` (plus alpha when not opaque) or "none". |
| Palette | Grid/listbox of swatches; the highlight is the active descendant |
| Swatch | Option/gridcell named by `name`, selected when it equals the value. Invoke = `.Activate`. |
| More colours | Dialog with a text field (Hex), sliders (R, G, B, A: 0–255) and buttons (OK, Cancel) |
| Disabled picker | Disabled button; swatches not invokable |

Colour is never the only cue. Swatches carry names. The selected swatch has an extra outline in the accent colour and the highlighted one a double outline in the text colour (white on the dark chrome; see [host-chrome.md](host-chrome.md)). Swatch colours are the app's own and are never themed. More colours shows numeric values.

## Not included

- An HSV/HSL field or hue wheel: More colours is RGB, hex and alpha.
- An eyedropper, recent colours, or a gradient editor. An app can keep recent colours itself by adding them as swatches.
- Nested pickers, or a picker on an editable field.
