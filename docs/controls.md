# Controls

`dagda/controls` is a small themed control set built on Dagda's
primitives: buttons, toolbars, list and outline rows, tabs, checkboxes and
switches, sliders, split panes, dialogs and labelled text inputs. Every
control is keyboard-operable, reachable by drivers through the stable ID you
give it, and painted from one token set in a light or a dark theme.

`examples/controls-gallery` shows one entry per control and variant. Browse
it by hand, by keyboard or through the driver, or capture any entry
headlessly:

```sh
./scripts/odin.sh build examples/controls-gallery -collection:dagda=. -out:build/controls-gallery
build/controls-gallery                                     # browse
build/controls-gallery --list                              # entry names
build/controls-gallery --entry slider/stepped --theme dark --scale 1.5 \
    --size 480x640 --snap build/slider.png --tree build/slider.json
```

## Using the controls

The host borrows each `sdlhost.App` table once, with a fixed length. A
`controls.Ui` therefore allocates its tables once, `attach` hands them to the
App, and each canvas build refills them between `ui_begin` and `ui_end`.
Unused slots are padded with entries the host ignores.

```odin
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

Model :: struct {
	ui:   controls.Ui,
	bold: bool,
	zoom: f32,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	m := (^Model)(user_data)
	size, _ := sdlhost.current_viewport()
	controls.ui_begin(&m.ui, size)
	tb := controls.toolbar_begin(&m.ui, {100, "editor.toolbar"}, {0, 0, size.width, 44})
	controls.toolbar_button(&m.ui, &tb, {101, "format.bold"}, "Bold", m.bold)
	controls.toolbar_end(&m.ui, &tb)
	controls.slider(&m.ui, {102, "view.zoom"}, {16, 60, 320, 32}, m.zoom, 25, 400, 25)
	return controls.ui_end(&m.ui)
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	m := (^Model)(user_data)
	ev := controls.activate(&m.ui, id) or_return
	return apply(m, ev)
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	m := (^Model)(user_data)
	ev := controls.key(&m.ui, key, mods, sdlhost.current_focused_button()) or_return
	return apply(m, ev)
}

on_pointer :: proc(user_data: rawptr, pe: sdlhost.Pointer_Event) -> bool {
	m := (^Model)(user_data)
	ev := controls.pointer(&m.ui, pe) or_return
	return apply(m, ev)
}

apply :: proc(m: ^Model, ev: controls.Event) -> bool {
	switch ev.item {
	case 101: m.bold = ev.checked
	case 102: m.zoom = ev.value
	}
	return true
}

main :: proc() {
	m := new(Model)
	m.zoom = 100
	controls.ui_init(&m.ui, .Light)
	app := sdlhost.App{title = "Editor", width = 800, height = 600, user_data = m,
		canvas = canvas, handle = handle, on_key = on_key, on_pointer = on_pointer}
	controls.attach(&m.ui, &app)
	sdlhost.run(app)
}
```

Your model owns every piece of control state: which tab or row is selected,
whether a box is checked, a slider's value. A control reports what happened as
a `controls.Event`. You update the model, and the next build draws the
result. `activate`, `key` and `pointer` return `ok = false` for elements the
`Ui` did not build, so your own elements are handled as before.

`attach` sets `graphics`, `label_styles`, `button_styles`, `toggle_buttons`,
`editable_text_targets`, `field_editing_colors`, `text_placeholders`,
`accessibility_nodes` and `palette`. It also turns on `text_edit.enabled`. If
your app uses one of those tables for elements of its own, build them through
the `Ui` too, or keep them out of the controls' window.

### Adopting a few controls in an existing app

An app that already builds its own canvas can still use a few controls. Keep
one `Ui` from `ui_init`: it allocates the tables that the hit map and
overflow checks need, so a `Ui` with hand-wired slices reports `overflow`.
Build the controls between `ui_begin` and `ui_end`. Copy
`ui.elements[:ui.n_elements]` and the style and toggle entries into your own
tables, or point `App.button_styles` and the others at the `Ui`'s. Route
`activate` and `key` for those IDs through the `Ui`.

## Controls

| Control | Call | Event | Keys (focused) |
| --- | --- | --- | --- |
| Button | `button(ui, info, rect, text, variant)`: `.Standard`, `.Primary`, `.Danger`, `.Quiet` | `.Pressed` | Space, Enter |
| Toolbar | `toolbar_begin`, `toolbar_button` (`toggled` makes it a toggle item), `toolbar_separator`, `toolbar_end` | `.Pressed`, or `.Toggled` with `checked` | Space, Enter |
| List and outline | `list_begin(..., outline)`, `list_row(..., selected, depth, disclosure)`, `list_end` | `.Row_Selected`; a disclosure gives `.Row_Expanded` with the row's ID in `item` | Up/Down, Home/End select |
| Tabs | `tabs(ui, info, rect, items, selected)`, which returns the panel's content rect | `.Tab_Selected` with `index` | Left/Right, Home/End select |
| Checkbox | `checkbox(ui, info, rect, text, state)`: `.Off`, `.On`, `.Mixed` | `.Toggled` | Space, Enter |
| Switch | `toggle_switch(ui, info, rect, text, on)` | `.Toggled` | Space, Enter |
| Slider | `slider(ui, info, rect, value, lo, hi, step, format)` | `.Value_Changed` with `value` | arrows step, Page Up/Down a tenth, Home/End |
| Split pane | `split(ui, info, rect, ratio, vertical, min_ratio)`, which returns both panes | `.Value_Changed` with the ratio | Left/Right (Up/Down when vertical) |
| Dialog | `dialog_begin`, `dialog_button(..., is_default, is_cancel)`, `dialog_member`, `dialog_end` | `.Pressed`; `.Dismissed` from Escape or the cancel button | Escape |
| Text input | `text_input(ui, info, rect, caption, value, placeholder, error)` | your `text_edit.on_commit` | the host's text editing |
| Label, panel | `label(ui, info, rect, text, style)`, `panel(ui, id, rect)` | none | none |

A pointer press or drag on a slider sets its value, and one on a split
divider moves the divider. A dialog's scrim takes every pointer press outside
the panel. The app decides whether a text input's value is valid and passes
the message as `error`. The field is then outlined in the danger colour and
the message is shown under it.

A control is built whole or not at all. If any table (elements, painted
parts, styles, toggles, edit targets, scopes and members, formatted text)
lacks room for all of it, nothing it added stays in any table. It is not
drawn and it cannot be activated. `ui.overflow` reports the drop; raise the
matching `Capacity` field.

The toolbar lays its items left to right. An item that does not fit is left
out: it is neither painted nor reachable. `toolbar_button` returns
`ok = false` for it, and `Toolbar.hidden` counts what was left out. Offer
those commands another way, or lay the bar out to fit. The gallery's
`wrapped_toolbar` breaks a bar into extra rows at its separators, so its own
chrome and the toolbar demo stay complete at 480 points and 200%.

## Stable IDs

The element you act on always carries the `Object_Info` you pass in. This
covers a button, a toolbar item, a row (pass the item's own identity, never
its index), a tab, a checkbox, a slider, a divider, a dialog button and a
field. Drivers find it by that ID and role:

```sh
build/dagda invoke --app controls-gallery --role format.bold --json
build/dagda inspect --app controls-gallery --role slider.value --json   # "text":"40"
```

Parts that only paint, and secondary labels, take IDs derived from their
control's ID with `controls.part_id(id, n)`:

| Part | ID | Role |
| --- | --- | --- |
| a slider's value label | `part_id(id, 3)` | `slider.value` |
| a text input's caption | `part_id(id, 1)` | `field.label` |
| a text input's error | `part_id(id, 2)` | `field.error` |
| an outline row's disclosure | `part_id(row, 1)` | `list.disclosure` |
| a dialog's title | `part_id(id, 2)` | `dialog.title` |
| a dialog's scrim | `part_id(id, 1)` | `dialog.scrim` |

Derived IDs are spread over the 64-bit range, away from small sequential app
IDs. A clash would make `dagda.resolve` reject the frame, so it is loud, not
silent. `DEFAULT_RESERVED_ID` (`0xDA6DA0C0FFFFFFFF`) pads the tables, so
never use it for an element. `ui_init` takes another value if you need it.

Toggle items, checkboxes, switches and tabs report their state to drivers as
`"toggle":"on"|"off"|"mixed"`.

## Themes and tokens

`controls.tokens(.Light | .Dark, scale)` is the one set of named values every
control paints with. Colours are named by purpose (`surface`, `text_muted`,
`accent`, `selection`, `danger`, `focus` and so on). Metrics are in canvas
units, multiplied by `scale`. `set_theme(ui, scheme, scale)` switches both
the tokens and the window palette on the next build, without touching focus
or a text session.

Both sets meet WCAG 2.2 AA, and `test_tokens_meet_contrast_floors` enforces
it: 4.5:1 for text on every surface it is drawn on, and 3:1 for the focus
ring, control outlines and accent fills.

`palette_of(tokens)` fills `dagda.Palette`, which `attach` hands to
`App.palette`. That makes the sheet, letterbox, unstyled labels and buttons,
the focus ring and editable fields follow the theme as well. Any app can use
`App.palette` and `App.button_styles` without the controls package:

- **`App.palette: ^dagda.Palette`**: window colours, each a `Maybe`. Unset
  colours keep the host's own. The host reads the palette at paint time, so
  rewriting it (and requesting a rebuild) switches the theme live.
- **`App.button_styles: []dagda.Button_Style_Entry`**: a per-button fill,
  hover and pressed fill, border, text colour, corner radius, font size and
  text alignment. A fill or border with alpha 0 is not painted, so shapes
  drawn earlier show through a button that still takes the click.

The order, most specific first: per-element tables (`Label_Style`,
`Button_Style`, `Field_Editing_Colors`), then `App.editing_colors` for
fields, then `App.palette`, then the system appearance (#170, through
`host_base_palette`), then the built-in dark colours. Toggle buttons
without a style, dropdowns, menus, popups, tooltips and scrollbars keep their
built-in colours.

## Keyboard and focus scopes

Every interactive part of a control is a host button or field, so Tab and
Shift+Tab reach it and Space or Enter activates it. Arrows, Home/End and
Page Up/Down reach `controls.key` from `App.on_key` when the control has
keyboard focus.

Each control that is one keyboard group also declares a focus scope in
`controls.scopes(ui)`:

- a toolbar, a tab strip and a list each declare a `Toolbar` scope: one Tab
  stop, arrows move inside it, and its initial member is the first item or
  the selected tab or row;
- a dialog declares a `Modal` scope, with its default button as initial focus.
  Everything focusable built between `dialog_begin` and `dialog_end` is
  inside it. A button, checkbox, slider or field becomes a member. A toolbar,
  tab strip or list becomes a child scope, so it is still one Tab stop
  inside the modal's trap. Members keep their declaration order, even when
  the dialog's buttons come before and after the toolbar.

With #179, arrows on a Toolbar scope's axis move focus and do not reach
`on_key`. To make the selection of tabs or list rows follow focus, select
the member reported by `App.on_focus_change` (`entered = true`). Keep
sliders and split dividers out of toolbars: their arrows would move focus
instead of the value.

These mirror `dagda.Focus_Scope` from #179 field for field. Until #179 lands,
the host does not read them, and every control element is its own Tab stop.
Once it lands, `attach` passes them to `App.focus_scopes`. That makes a
toolbar or tab strip one Tab stop, traps Tab inside an open dialog, and
returns focus to the opener when the dialog closes.

## Capturing the gallery

`tests/controls/gallery_capture.py` captures every entry in both themes, at
scales 1, 1.5 and 2, and at widths 480 and 960 (height 640). It takes each
capture twice and checks the following:

- both runs are byte-identical;
- the tree names the entry and has unique IDs;
- the entry's own controls are present;
- the gallery's browsing, theme and scale controls and the toolbar demo's
  commands are reachable and wholly inside the window;
- the picture is not blank and shows the theme's sheet colour.

CI uploads the captures as `controls-gallery-captures`, with a
`manifest.json` of SHA-256 sums. `tests/controls/gallery_e2e.py` drives the
gallery from a separate process through the `dagda` CLI, on both headless
backends.

## Known gaps

- **Focus scopes:** toolbar, tab strip and list arrow-key focus movement,
  and the dialog focus trap and focus return, wait for #179. Until then, the
  arrow keys change the selection or value but do not move the focus ring.
- **Field text size:** an editable field paints its text at the host's 24
  points (scaled by the canvas), whatever the token font size. Text inputs
  are therefore 40 points tall, against 32 for buttons. A per-field font
  size is a host change of its own.
- **Toolbar text width:** toolbar item widths are estimated from character
  count, not measured.
