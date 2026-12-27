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
- **Timing.** As for `request_text_focus`: call it from `App.handle`,
  `App.on_action`, `App.on_key`, a menu command or a builder. It applies on
  the rebuild that follows the callback (a builder's request, on the rebuild
  running that builder); a callback that asks for no rebuild drops it. The
  last focus request of a callback wins.
- **Refusals now.** It returns false, changing nothing, when the ID is not an
  editable field, during an IME composition in any field, and outside a
  host-thread callback.
- **Refusals when it applies.** Like `request_text_focus`, it is checked
  against the frame rebuilt after the callback, not the one on screen when
  you call it. There it does nothing, leaving focus and selection as they
  were, if the field is not in that frame, is outside a modal open in it, or
  an IME composition has started since.
- **Notifications.** `App.on_text_selection` and `App.on_focus_change` hear
  the result as they would a selection the person made. A request refused
  when it applies reports nothing: true means "queued", and the selection
  callbacks, or `save_text_focus` in a later callback, tell you whether it
  took.

### Fields that appear on the same rebuild

Because the request is checked on the rebuilt frame, one callback can show a
field and select text in it (#306): step to a match on another slide, open
the speaker notes pane on a match in it, or open a find bar with its query
pre-selected.

```odin
next_match :: proc(app: ^App_State, m: Match) -> bool {
	app.selected_slide = m.slide // the slide's fields are built on this rebuild
	if m.in_notes {
		app.notes_open = true // so is the notes pane
	}
	sdlhost.request_text_selection(m.field, m.start, m.end)
	return true // ask for the rebuild that applies it
}
```

To start editing from the first character typed while nothing is focused,
which a selected cell or shape needs, call these from
`App.on_unfocused_text` ([type-to-edit.md](type-to-edit.md)). The host
then enters that character in the field.

A builder may also call `request_text_selection` or `restore_text_snapshot`;
the rebuild running that builder applies it. Prefer the callback that
changed the state, though: a builder runs on every rebuild, so it has to
remember not to ask again. `save_text_focus` reads the frame on screen, so
call it from a callback, not a builder: while a builder runs the previous
frame has already been released, and it returns `ok = false`.

## Selecting with the mouse

Every editable field has these gestures with nothing to turn on (#458). They
match [selectable labels](label-selection.md):

| Gesture | Selects |
| --- | --- |
| Double-click | The word under the pointer; past the end of a line, its last word |
| Triple-click | The paragraph up to its hard line breaks; all of a single-line field |
| Drag after either | More whole words or paragraphs, in either direction |
| Shift+click | From the existing anchor to the pointer |

- A fourth click places the caret again, and the cycle repeats.
- After a double or triple press the pointer must move 4 points before it
  counts as a drag, so a small tremor does not add the next word.
- In a [masked field](masked-fields.md) whose text is hidden, both gestures
  select the whole value, so word boundaries stay hidden.
- A mention or other atomic range is always selected whole.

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
  `request_text_selection`, including the timing: the field need only be in
  the frame rebuilt after the callback, so a callback that goes back to the
  slide the snapshot was taken on can restore it. Then:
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

## Keys in a focused field

Unbound fields keep Escape, Enter, Shift+Enter, Up, Down, PageUp and PageDown
for text editing and caret movement. Apps that need a focused single-line field
(such as a find bar or combobox filter) to claim unmodified `escape`, `enter`,
`shift-enter`, `up`, `down`, `pageup`, or `pagedown` can bind them with an
explicit `key_contexts` context (see [keymaps](keymaps.md#which-binding-runs));
in multiline fields, those keys keep paragraph and vertical caret movement
unless the binding's context is attached directly to the multiline field.
`examples/find-bar` continues to use F3, Shift+F3 and Primary+F.

## Tests

- `dagda/sdlhost/text_selection_request_test.odin`: direction and grapheme
  clamping, the find-bar round trip with exact scroll restoration, the
  revision-changed clamp, refusals (not editable, absent, composition, no
  rebuild, outside a callback), notifications and the driver ops.
- `dagda/sdlhost/text_selection_deferred_test.odin` (#306): selecting in a
  field shown by the same callback and in a field on a newly selected page,
  restoring a snapshot taken on another page, a builder's request, and the
  checks made on the rebuilt frame (still absent, a modal opening or closing
  on that rebuild, a composition started before it applied).
- `dagda/sdlhost/text_edit_click_selection_test.odin` (#458): word and
  paragraph clicks and drags in single-line, multiline, styled, masked and
  atomic fields, and a double-click on a word cut off at the field's edge.
  `examples/word-editing/tests/e2e_word_editing.py` runs the clicks through
  a real process.
- The acceptance test drives the example with real keys and clicks:

```sh
SDL_VIDEODRIVER=dummy python3 examples/find-bar/tests/e2e_find_bar.py
```
