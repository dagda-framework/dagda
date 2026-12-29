# Controls

`dagda/controls` is a small themed control set built on Dagda's
primitives: buttons, toolbars, list and outline rows, tabs, checkboxes and
switches, sliders, split panes, dialogs and labelled text inputs. Every
control is keyboard-operable, reachable by drivers through the stable ID you
give it, and painted from one token set in a light or a dark theme.

`examples/controls-gallery` opens on an overview of every control family,
with one page per family (its variants side by side) in the sidebar. Browse
it by hand, by keyboard or through the driver, or capture any page
headlessly:

```sh
./scripts/odin.sh build examples/controls-gallery -collection:dagda=. -out:build/controls-gallery
build/controls-gallery                                     # browse
build/controls-gallery --list                              # page names and titles
build/controls-gallery --entry sliders --theme dark --scale 1.5 \
    --size 480x640 --snap build/sliders.png --tree build/sliders.json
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

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	m := (^Model)(user_data)
	ev := controls.focus_changed(&m.ui, change) or_return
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
		canvas = canvas, handle = handle, on_key = on_key, on_pointer = on_pointer,
		on_focus_change = on_focus_change}
	controls.attach(&m.ui, &app)
	sdlhost.run(app)
}
```

Your model owns every piece of control state: which tab or row is selected,
whether a box is checked, a slider's value. A control reports what happened as
a `controls.Event`. You update the model, and the next build draws the
result. `activate`, `key`, `pointer` and `focus_changed` return `ok = false`
for elements the `Ui` did not build, so your own elements are handled as
before.

`attach` sets `graphics`, `label_styles`, `button_styles`, `toggle_buttons`,
`editable_text_targets`, `field_editing_colors`, `text_placeholders`,
`accessibility_nodes`, `focus_scopes` and `palette`. It also turns on
`text_edit.enabled`. If
your app uses one of those tables for elements of its own, build them through
the `Ui` too (see [Building your own controls](#building-your-own-controls)), or keep them out of the controls' window.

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
| Toolbar | `toolbar_begin`, `toolbar_button` (`toggled` makes it a toggle item), `toolbar_separator`, `toolbar_end` | `.Pressed`, or `.Toggled` with `checked` | Left/Right, Home/End move focus; Space, Enter |
| List and outline | `list_begin(..., outline)`, `list_row(..., selected, depth, disclosure)`, `list_end` | `.Row_Selected`; a disclosure gives `.Row_Expanded` with the row's ID in `item` | Up/Down, Home/End move focus and select; Right/Left open and close an outline row |
| Tabs | `tabs(ui, info, rect, items, selected)`, which returns the panel's content rect | `.Tab_Selected` with `index` | Left/Right, Home/End move focus and select |
| Checkbox | `checkbox(ui, info, rect, text, state)`: `.Off`, `.On`, `.Mixed` | `.Toggled` | Space, Enter |
| Switch | `toggle_switch(ui, info, rect, text, on)` | `.Toggled` | Space, Enter |
| Slider | `slider(ui, info, rect, value, lo, hi, step, format)` | `.Value_Changed` with `value` | arrows step, Page Up/Down a tenth, Home/End |
| Split pane | `split(ui, info, rect, ratio, vertical, min_ratio)`, which returns both panes | `.Value_Changed` with the ratio | Left/Right (Up/Down when vertical) |
| Dialog | `dialog_begin`, `dialog_button(..., is_default, is_cancel)`, `dialog_member(..., initial)`, `dialog_end` | `.Pressed`; `.Dismissed` from Escape or the cancel button | Tab stays inside; Escape, also from a field; Return in a single-line field presses the default button |
| Text input | `text_input(ui, info, rect, caption, value, placeholder, error)` | your `text_edit.on_commit` | the host's text editing |
| Field | `field(ui, info, rect, value, placeholder, name, invalid)`: a text input without the caption, at the rect's height | your `text_edit.on_commit` | the host's text editing |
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

### Disabled controls

`button`, `icon_button`, `toolbar_button`, `toolbar_icon_button`,
`checkbox`, `toggle_switch`, `slider`, `segmented`, `select`,
`text_input` and `field` take `disabled := false`, and a `Segment` has
its own `disabled`. A disabled control:

- is drawn faded and still shows its state (a checked box, a slider's
  value, the selected segment);
- is not a Tab stop or a member of its toolbar's or dialog's focus scope;
- offers drivers no actions, so an `invoke` is refused
  (docs/disabled-buttons.md), and reports no event to `activate`, `key`,
  `pointer` or `focus_changed`;
- reports `disabled = true` from `describe`.

A disabled field is not an edit target: drivers read its text but cannot
edit it. Turn a control off when it does not apply, rather than hiding it,
so the layout stays still: a blur slider without a shadow, a border colour
at width 0. `examples/compact-controls` turns off everything below its
Lock layer switch.

### Building your own controls

A control the package has no builder for (a stepper, a spreadsheet cell, a
document surface) is built into the same `Ui` with the procs in
`dagda/controls/widget.odin`. Use them instead of writing to the `Ui`'s
tables (`ui.elements`, `ui.button_styles` and the rest): they admit a
control whole or drop it whole, keep focus scopes and dialogs working, and
keep the tables valid for the host.

| Proc | What it does |
| --- | --- |
| `widget_begin`, `widget_end` | Admit everything built in between, built-in controls included, as one control |
| `element(ui, info, kind, rect, text, focus, disabled)` | Add an element of your own; a Button joins the open dialog's focus trap |
| `style_button`, `style_label`, `button_face` | Give it a look; `button_face` is the package's face for a variant |
| `set_toggle(ui, id, state)` | Give an element a toggle state drivers read, or replace a control's |
| `set_accessible(ui, node)` | Set or replace what assistive technology reads for an element |
| `toolbar_slot(ui, tb, id, width)` | Reserve room in a toolbar for your own item; it joins the toolbar's scope and counts as an item |
| `element_of`, `button_style_of`, `label_style_of`, `graphic_of` | The entry a control built for an ID in this build, to adjust right after building it |
| `focus_group(ui, info)`, `group_add(ui, g, id)` | A Group focus scope of your choosing: each member is a Tab stop, and a pressed member takes keyboard focus |
| `field(..., look = {font_size, text, background, boxless})` | An editable field with its own text size and colours; `boxless` drops the box for a document body |
| `scroll_end(..., content_width = w)` | Content wider than the viewport, such as a sheet, scrolls sideways too |
| `text(..., family = name)` | App text in a font family of its own, such as a slide's typeface |

```odin
w := controls.widget_begin(ui)
controls.element(ui, {MINUS, "qty.down"}, .Button, minus_rect, "-", disabled = qty <= 0)
controls.style_button(ui, MINUS, controls.button_face(ui, .Quiet))
controls.field(ui, {QTY, "qty.value"}, value_rect, qty_text, name = "Quantity")
controls.button(ui, {PLUS, "qty.up"}, plus_rect, "+")
controls.widget_end(ui, w)
```

Your own elements reach `App.handle` as before: `activate` returns
`ok = false` for an ID it did not build as a control, so handle yours
first or after. `examples/compact-controls` builds its width stepper this
way and puts a zoom field in a toolbar slot. The three real-app examples
build everything through these procs: `examples/writer-toolbar` (a
boxless document field and toolbar slots), `examples/grid-inspector` (a
sheet wider than its scroll area) and `examples/slide-inspector` (slide
text in the slide's font and an inspector focus group).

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

### Density

`set_density(ui, .Compact)` sets every control tighter for dense
professional tools, such as a formula bar or an inspector: 26-point
controls instead of 32, 24-point rows, tighter padding and gaps, one
point smaller body, control and caption text, and 13-point section
headings instead of 15. Checkbox boxes, switches and slider thumbs
shrink with it. The colours do not change. The density stays through
`set_theme`, `follow_system` and `use_skin`, and applies to skins too:
`with_density(tokens, density)` scales whatever metrics a token set has.
`tokens(scheme, scale, high_contrast, density)` builds a set at a density
directly. Lay out with the token metrics (`px(t, t.control_h)`, `t.row_h`,
`t.pad`, `t.gap`) and the layout follows. `examples/compact-controls`
switches density live from its toolbar.

An app can register its own token sets as named [skins](skins.md) (#314),
with a gradient, image, bevel or shadow for each surface role in
`Tokens.surfaces`, and switch between them live with `use_skin`.

### Following the system appearance

`controls.follow_system(ui, scale)` sets the theme from the system appearance
(#170): its light or dark scheme (`scheme_for`), and its high contrast
preference. Call it from the canvas builder while the app has no theme of its
own; the host rebuilds when the appearance changes. When the app (or its user)
picks a scheme, call `set_theme(ui, scheme, scale, high_contrast)` instead, and
the system no longer moves the scheme. The gallery follows the system until
Light or Dark is chosen (or `--theme` is passed); its System button follows
again. Contrast always follows the system: high contrast draws every outline
in `border_strong` and secondary text in `text`, and still meets the floors
above. Headless runs pin the system to dark, so captures stay deterministic.
`attach` makes the `Ui`'s palette `App.palette`, an explicit app palette, so
the host paints the window in the controls' colours, never over them in the
system's own; `follow_system` is what keeps the two in step.

`palette_of(tokens)` fills `dagda.Palette`, which `attach` hands to
`App.palette`. That makes the sheet, letterbox, unstyled labels and buttons,
the focus ring and editable fields follow the theme as well, and the host's
own menus, dropdowns, colour pickers and toggle buttons
([host-chrome.md](host-chrome.md), #238). Any app can use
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
`host_base_palette`), then the built-in dark colours. Host chrome (menus,
dropdowns, colour pickers, toggles, and scrollbars) follows the palette and
tokens (see [host-chrome.md](host-chrome.md)); tooltips keep their built-in
colours unless a popup surface paints them.

## Keyboard and focus scopes

Every interactive part of a control is a host button or field, so Tab and
Shift+Tab reach it and Space or Enter activates it. Sliders, split dividers
and outline rows take their other keys through `controls.key` from
`App.on_key`.

Each control that is one keyboard group declares a focus scope
(`dagda.Focus_Scope`, see [focus-scopes.md](focus-scopes.md)). `attach`
hands them to `App.focus_scopes`, and `controls.scopes(ui)` returns the
ones the last build declared:

- **Toolbar scopes:** a toolbar, a tab strip and a list each declare one
  (`Horizontal`, `Horizontal` and `Vertical`). Each is one Tab stop. The
  arrows on its axis and Home/End move focus between its members, and never
  reach `on_key`. Tab back in returns to the member focused last, else the
  initial one: the first item, or the selected tab or row. Off-axis keys
  still reach `on_key`, so Right and Left open and close a focused outline
  row.
- **Modal scope:** a dialog declares one. When it opens, focus moves to its
  default button, or to the member `dialog_member` names `initial` (see
  [A dialog that opens in a field](#a-dialog-that-opens-in-a-field)). Tab
  stays inside it, and presses outside it are inert.
  When it closes, focus returns to the element that opened it. Everything
  focusable built between `dialog_begin` and `dialog_end` is inside it: a
  button, checkbox, slider or field is a member, and a toolbar, tab strip
  or list is a child scope, still one Tab stop inside the trap. Members
  keep their declaration order, even when the dialog's buttons come before
  and after a toolbar. Escape reaches `on_key` from a focused button or
  field and dismisses through `controls.key`, and so does Return from a
  single-line field, which presses the default button (#519).

**Selection follows focus** in tab strips and lists. When an arrow moves
focus to an unselected tab or row, `controls.focus_changed` (from
`App.on_focus_change`) reports `.Tab_Selected` or `.Row_Selected`.
Entering the strip or list by Tab, Shift+Tab or a press selects nothing.
The host enters at the member focused last, and that member need not be
the selection if the selection changed another way, for example through a
driver `invoke`. A press on a member selects it through `activate`, as
before.

Keep sliders and split dividers out of toolbars: their arrows would move
focus instead of the value. A scope's ID is `part_id(control, 1)` for a
toolbar, tab strip or list, and the dialog's own ID for a dialog.

### A dialog that opens in a field

A dialog that asks for text should open with the caret in its first field
(#518). Name the field with `dialog_member(..., initial = true)`, before or
after building it and the buttons:

```odin
d := controls.dialog_begin(ui, {DIALOG, "form.dialog"}, "Rename file", {420, 262})
controls.text_input(ui, {NAME, "form.name"}, {d.body.x, d.body.y, d.body.width, fh}, "Name", name)
controls.dialog_member(ui, &d, NAME, initial = true)
controls.dialog_button(ui, &d, {RENAME, "form.rename"}, "Rename", is_default = true)
controls.dialog_button(ui, &d, {CANCEL, "form.cancel"}, "Cancel", is_cancel = true)
controls.dialog_end(ui, &d)
```

While a field inside a modal dialog has focus (#519):

- **Escape** reaches `on_key`, and `controls.key` turns it into the cancel
  button's `.Dismissed`, the event a click on Cancel or a driver `invoke`
  gives. A dialog with no cancel button ignores it.
- **Return** (or keypad Enter) in a single-line field reaches `on_key` too,
  and `controls.key` turns it into the default button's `.Pressed`. A
  multiline field keeps Return for line breaks.
- **What comes first:** an IME composition (Escape cancels it, and goes no
  further), a text drag, open menus and popups, and a `key_contexts` binding
  on the field, such as a combobox's: Escape with its list open closes the
  list, and the next Escape dismisses the dialog. Modified keys
  (Shift+Return) stay with the field.

A field in a non-modal dialog, or outside any dialog, keeps both keys.
[examples/dialog-form](../examples/dialog-form/main.odin) is a dialog made of
a field and a combobox, and its test drives each case.

## Capturing the gallery

`tests/controls/gallery_capture.py` captures every page in both themes, at
scales 1, 1.5 and 2, and at widths 480 and 960 (height 640). It takes each
capture twice and checks the following:

- both runs are byte-identical;
- the tree names the page and has unique IDs;
- the page's own controls are present;
- the gallery's browsing, theme and scale controls and the toolbar demo's
  commands are reachable and wholly inside the window;
- the picture is not blank and shows the theme's sheet colour.

CI uploads the captures as `controls-gallery-captures`, with a
`manifest.json` of SHA-256 sums. `tests/controls/gallery_e2e.py` drives the
gallery from a separate process through the `dagda` CLI and the driver's
`focus` op, on both headless backends. It covers the following:

- Tab traversal, with the toolbars and the sidebar as one stop each;
- toolbar arrows, Enter on a focused item, and Shift+Tab back to the
  member focused last;
- selection following focus in the sidebar and the tab strip;
- outline rows opened and closed with Right and Left;
- the dialog's trap and its focus return to the opener.

## Known gaps

- **Toolbar text width:** toolbar item widths are estimated from character
  count, not measured.
