# Popovers

A popover is a floating panel the app fills with its own elements and the
host anchors to the text caret of a field, to an element, or to a point. Use
it for @mention, #channel and :emoji: completion, emoji pickers and profile
cards (#346).

The app owns what is in the popover and whether it is listed. The host owns
where it is, its highlight, its keyboard and pointer handling, and when it
should close; it reports each of those through `App.on_popover`.

[`examples/popovers`](../examples/popovers/main.odin) completes @mentions in a
message field and opens a profile card from a button.

## API

```odin
state.rows = {ANN_ROW, ANNIKA_ROW, ANAND_ROW}
state.popovers[0] = {
	info      = {id = MENTION_LIST, role = "mention.popover"},
	anchor    = .Caret,     // .Caret, .Element or .Point
	anchor_id = MESSAGE_FIELD,
	side      = .Below,     // preferred side: .Below, .Above, .Right, .Left
	size      = {w, h},     // builder units
	content   = state.rows[:],
	items     = state.rows[:],
}
// ...and the rows themselves, as ordinary canvas elements in
// popover-local coordinates: {4, 4 + i * 28, w - 8, 28}.

sdlhost.run({
	// ...
	popovers   = state.popovers[:],
	on_popover = on_popover, // proc(user_data, sdlhost.Popover_Event) -> bool
})
```

`App.popovers` is borrowed like the other `App` tables: keep the backing
array in your app state and refresh it in the builder.

### Fields

- **`info`** is the popover's own ID and role. The host adds an element with
  this ID for the panel (kind `rectangle`), so the ID must not be used by any
  element, menu item, dropdown option, colour swatch or focus scope.
- **`anchor`**
  - `.Caret`: the caret of the editable field `anchor_id`, as the IME sees
    it (the caret's line band, `text_edit_caret_band`). The field must have
    text focus. Typing goes on in the field.
  - `.Element`: the bounds of element `anchor_id`. Keyboard focus moves into
    the popover when it opens and returns when it closes.
  - `.Point`: `point`, in builder units (canvas units in a canvas, window
    points in a view). Focus moves as for `.Element`.
  - `.None` (the zero value) leaves the slot unbound.
- **`side`** is where the popover prefers to be. When the panel does not fit
  there and the opposite side has more room, it flips. It then shifts along
  the anchor's edge, and is clamped, to stay inside the window (inside the
  fitted canvas for a canvas app). `.Below` and `.Above` align its left edge
  with the anchor's; `.Right` and `.Left` align its top. The panel is placed
  on whole logical points.
- **`size`** is the panel's size in builder units. Measure the content with
  the [text measurement API](text-measurement.md), as the example does with
  `sdlhost.measure_text`.
- **`content`** lists the elements shown in the panel. Build them in your
  view or canvas as usual. In a canvas, a content element's rectangle is
  measured from the panel's top-left corner. In a flow view, the content
  keeps its rows and moves to the top of the panel. The host moves them to
  the end of the frame, after the panel, so they paint over everything else
  and are hit first, and clips them to the panel.
- **`items`** are the content rows that Up and Down highlight and that Enter,
  Tab, a press, a driver `invoke` or an assistive press accept, in order.
  Each must also be in `content`. A disabled button is skipped. Leave
  `items` empty for a panel without a list, such as a profile card.

At most one popover is shown: the first valid entry. An entry is valid when
its anchor is not `.None`, its size is positive, its ID is free, at least one
content element is in the frame and `App.on_popover` is set.

### `App.on_popover`

`on_popover(user_data, ev) -> bool` runs on the host thread.
`current_action_origin()` is `.Local` or `.Driver`. Return true to rebuild;
the host always rebuilds after `.Accept` and `.Dismiss`.

| `ev.kind` | When | Fields |
| --- | --- | --- |
| `.Highlight` | Up/Down, hover or a driver moved the highlight | `item_id`, `has_item` |
| `.Accept` | Enter, Tab, a press on an item, `invoke`, `popover-set accept` | `item_id` |
| `.Dismiss` | the popover should close | `reason` |

Dismissal reasons: `.Escape`, `.Outside_Press`, `.Deactivated` (the window
lost focus), `.Anchor_Hidden` (the anchor left the frame or its scroll
container's view, or the caret's field lost text focus) and `.Driver`.

The popover closes when the app stops listing it, usually in the
`.Accept` and `.Dismiss` handlers. An app that keeps listing it after a
dismissal keeps it open. `.Anchor_Hidden` is reported once while the entry
stays listed; meanwhile nothing of the popover paints, and its content is
listed with zero bounds and no actions.

The highlight starts on the first item and follows its item ID across
rebuilds. The first highlight, and one a rebuild moves, are not reported as
`.Highlight`.

## Input

Menus, dropdown lists, the colour picker, the command palette and an IME
composition are in front of a popover and keep their keys and presses.
Opening a popover closes menus and those popups.

| Key or pointer | Effect |
| --- | --- |
| Up / Down | Move the highlight (disabled items skipped, no wrap). With no items they go on to the focused element |
| Enter, keypad Enter, Tab | Accept the highlighted item. With no item they go on (Tab moves focus) |
| Escape | Dismiss (`.Escape`) |
| Pointer over an item | Highlight it |
| Press on an item | Accept it |
| Press on the panel's background | Nothing |
| Press on other content | Ordinary: buttons activate, fields take focus |
| Press outside the panel | Dismiss (`.Outside_Press`); the press goes no further and its release is swallowed |
| Window loses focus | Dismiss (`.Deactivated`) |

Only plain keys count: with Shift, Ctrl, Alt or Command held, the keys go
where they would without the popover.

### Focus

- **Caret popovers** never take focus. Every other key, typing included,
  goes to the field, so the person keeps typing `@ann` while the list
  narrows. A press on passive content (not a button or field) does not blur
  the field. A caret popover moves with the caret, also when the caret moves
  without a rebuild.
- **Element and point popovers** add a Modal [focus scope](focus-scopes.md)
  over their content. When the popover opens, focus moves to its first Tab
  stop, Tab stays inside it, and when it closes focus returns to where it
  was. When nothing had focus, an element popover's focusable anchor counts
  as where it was, so a card opened with the pointer gives focus back to its
  button.

## Looks

The panel paints like the host's own popups: `Palette.popup_shadow` under
it, the chrome popup colour or `Palette.chrome_popup_surface` (#313) for its
fill, the chrome highlight colour or `chrome_highlight_surface` behind the
highlighted item's bounds, and the chrome popup border. Give item labels
`Label_Style{box = .None}` so the highlight shows through. Software, Metal
and OpenGL paint the panel's pixels identically at 1x and 2x.

## Driver

`inspect` lists the panel and the content:

```json
{"id":50,"role":"mention.popover","kind":"rectangle", ...,
 "popover":{"anchor":"caret","anchor_id":1,"side":"below","highlighted":100}}
{"id":100,"role":"mention.option","kind":"label", ...,
 "popover_content":{"popover":50,"item":true,"highlighted":true},"actions":["activate"]}
```

Items offer `activate`: `invoke 100 activate` accepts item 100 through
`on_popover`, never `App.handle`.

Two ops read and drive the shown popover:

```sh
dagda-client SOCKET raw '{"op":"popover"}'
dagda-client SOCKET raw '{"op":"popover-set","highlight":"next"}'   # or "previous", or an item ID
dagda-client SOCKET raw '{"op":"popover-set","accept":true}'        # or an item ID
dagda-client SOCKET raw '{"op":"popover-set","dismiss":true}'
```

`popover` replies `{"ok":true,"open":false}` or the popover's `id`, `role`,
`anchor`, `anchor_id`, `side`, `bounds`, `anchor_rect`, `highlight` and
`items` (each with `id`, `role`, `text` and `highlighted`). `popover-set`
applies `highlight`, then `accept`, then `dismiss`, with origin `.Driver`,
and replies with the state after the app's rebuild. Errors:
`Popover_Closed`, `No_Item`, `Composing`, `Invalid_Highlight`,
`Invalid_Accept`, `Invalid_Dismiss`.

Opening stays the app's: a driver types into the field (the `input` op or
`--control-stdin`) or invokes the control that lists the popover.

## Accessibility

The panel is reported as a menu (`Accessibility_Role.Menu`), and each item
as a menu item under it that can be activated. While a popover is shown, its
highlighted item is reported as the focused node, as the command palette's
row is; the caret field keeps its text selection reports. Name the panel
with an `App.accessibility_nodes` entry for its ID.

## Example and acceptance test

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/popovers/tests/e2e_popovers.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/popovers/tests/e2e_popovers.py
```

The unit tests are in `dagda/sdlhost/popover_test.odin` (including 1x/2x
software rendering) and `dagda/popover_test.odin` (placement).

## Not included

- More than one popover at a time, and popovers nested in popovers.
- Anchoring to a text offset other than the caret (the popover follows the
  caret, not the start of the `@` token).
- Scrolling inside the panel: list only as many rows as fit, or size the
  panel to them.
- Content in scroll containers or with app focus scopes of its own.
- A caret popover listed in the same rebuild as a `request_text_focus` for
  its field: the field must already have text focus.
