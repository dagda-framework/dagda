# Setting and restoring a field's selection

An app can give an editable field text focus with a chosen selection, and
put a field, its selection and its scroll position back after a non-modal
panel such as a find bar has had text focus (#290). Keyboard focus on
buttons and scopes is [`request_focus`](focus-scopes.md#focus-on-request).

`examples/find-bar` shows a whole Find and Replace flow: a long document
field, a find bar, F3 / Shift+F3 to select matches, Replace, and Primary+F or
Done to close the bar and return.

## Selecting from app code

```odin
// Next match, selected forward: the caret ends at the match's end.
sdlhost.request_text_selection(DOC_ID, start, end)
// Previous match, selected backward: the caret ends at the match's start.
sdlhost.request_text_selection(DOC_ID, end, start)
```

- **Offsets** are UTF-8 byte offsets into the field's committed text, as in
  [`Text_Selection`](../dagda/sdlhost/text_selection.odin). `caret < anchor`
  selects backward and `anchor == caret` places the caret.
- **Clamping.** Offsets are clamped to the text, then to grapheme
  boundaries, keeping the direction: the lower end rounds down and the upper
  end rounds up, so a partly covered grapheme (an accented letter, an emoji
  sequence) is selected whole. A collapsed caret rounds down. Clamping uses
  the text of the frame in which the request applies.
- **Scrolling.** The field keeps its scroll position and moves only as far
  as needed to show the caret.
- **Refusals.** It returns false, changing nothing, when the ID is not an
  editable field, is not in the frame, is outside an open modal, during an
  IME composition in any field, and outside a host-thread callback.
- **Timing.** As for `request_text_focus`: call it from `App.handle`,
  `App.on_action`, `App.on_key`, a menu command or a builder. It applies on
  the rebuild that follows the callback; a callback that asks for no rebuild
  drops it. The last focus request of a callback wins.
- **Notifications.** `App.on_text_selection` and `App.on_focus_change` hear
  the result as they would a selection the person made.

## Returning after a non-modal panel

`restore_text_focus` only works while no other field has had focus. A find
bar's own search field takes text focus, so save a snapshot first:

```odin
open_find :: proc(app: ^App_State) -> bool {
	app.saved, app.has_saved = sdlhost.save_text_focus()
	app.find_open = true
	return sdlhost.request_text_focus(FIND_ID) // the field appears on this rebuild
}

close_find :: proc(app: ^App_State) -> bool {
	app.find_open = false
	if app.has_saved {
		sdlhost.restore_text_snapshot(app.saved)
	}
	return true
}
```

- **`save_text_focus()`** returns a `Text_Focus_Snapshot` of the focused
  field: its ID, anchor and caret, scroll position, and the revision of its
  text (`App.text_version_of` when the field is versioned, else a hash of the
  text). It is plain data. `ok` is false with no focused field, during an IME
  composition, or off the host thread.
- **`restore_text_snapshot(snapshot)`** gives the field text focus with the
  saved selection, in the same direction, under the rules of
  `request_text_selection`:
  - if the text's revision is unchanged, the scroll position comes back
    exactly;
  - if the text changed (Replace, an edit, a collaborator), anchor and caret
    are clamped to the new text on grapheme boundaries and the caret is
    scrolled into view.

## Drivers

| Op | Access | Does |
| --- | --- | --- |
| `{"op":"text-selection"}` | Read | The focused field's selection and scroll position |
| `{"op":"text-select","id":N,"anchor":A,"caret":C}` | Mutate | `request_text_selection`, applied at once |

```json
{"ok":true,"active":true,"id":10,"anchor":24,"caret":3,"composing":false,"scroll":[0.00,0.00]}
{"ok":true,"active":false}
{"ok":false,"error":"Selection_Refused","reason":"composing"}
```

`reason` is `not_editable`, `not_found`, `modal` or `composing`. Offsets must
be non-negative integers; anything else is `Malformed_Request`. Multi-window
apps route both ops to a window like the other per-window ops.

## Keys in the find field

Escape, Enter and Shift+Enter in a focused text field belong to the field
today; letting an app bind them is #289. `examples/find-bar` uses F3,
Shift+F3 and Primary+F until then.

## Tests

- `dagda/sdlhost/text_selection_request_test.odin`: direction and grapheme
  clamping, the find-bar round trip with exact scroll restoration, the
  revision-changed clamp, refusals (not editable, absent, composition, no
  rebuild, outside a callback), notifications and the driver ops.
- The acceptance test drives the example with real keys and clicks:

```sh
SDL_VIDEODRIVER=dummy python3 examples/find-bar/tests/e2e_find_bar.py
```
