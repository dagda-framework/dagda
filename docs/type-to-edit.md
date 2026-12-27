# Starting an edit from typed text

In a spreadsheet you select a cell and start typing; in a slide editor you
select a shape and type into it. The first character starts the edit and is
entered. A Dagda app gets this by setting `App.on_unfocused_text` (#305).
It hears text typed while no editable field has text focus, and it can move
text focus to a field so the host enters the text there.

`examples/grid-inspector` uses it: with the grid focused, typing replaces
the active cell's content in the formula bar, and an input method
composition carries on there too.

## Wiring

```odin
on_unfocused_text :: proc(user_data: rawptr, typed: sdlhost.Unfocused_Text) -> bool {
	app := (^App_State)(user_data)
	if !app.has_selection {
		return false // nothing to edit: the text is dropped
	}
	app.editing = app.selected // the builder shows the shape's field
	return sdlhost.request_text_focus(field_of(app.selected))
}

app := sdlhost.App{
	// ...
	on_unfocused_text = on_unfocused_text,
}
```

- **`typed.text`** is the committed text. With `typed.composing` true it is
  instead the first preedit of an input method composition that is just
  starting. It is borrowed for the callback only.
- **Claiming.** Move text focus to a field inside the callback with
  `request_text_focus`, `request_text_selection`, `request_focus` or
  `restore_text_focus`, and return true. The rebuild that follows applies
  the focus, as for any of those calls. The field must already be listed in
  `App.editable_text_targets` when you ask, but it need only be drawn in the
  frame that rebuild builds, so a callback can show a shape's text field and
  focus it at once. Then the host delivers the same input to the field:
  - typed text is inserted at the field's caret, replacing its selection,
    as ordinary typing. `on_text_before_commit` sees a `.Typing` edit and
    `on_commit` the new text, so the app's undo groups it with the typing
    that follows, as it groups any typing.
  - a composition continues as that field's preedit: later updates and the
    final commit go to the field, the candidate window moves to its caret,
    and nothing is committed early.
- **Where the text goes.** `request_text_focus` puts the caret at the end
  of the field's text, so the text is appended. To replace the content, as a
  spreadsheet does, clear it in your model before you ask for focus (the
  grid inspector does this), or select it all with
  `request_text_selection(id, 0, len(text))`.
- **Declining.** Return false, or return true without asking for focus. The
  text is dropped. A declined composition is offered once, when it
  starts. Its later updates are not offered, and its final commit is offered
  as committed text, so an app that only edits from committed text can
  claim that instead.

## When text is offered

Only typing is offered. The callback is not called:

- while a field has text focus (the field takes the text, as before);
- while a modal focus scope, a menu, a popup, KeyTips or the command palette
  is open;
- for keys pressed with Ctrl, Cmd or Super, or with Alt outside macOS
  (shortcuts, menu access keys). Shift, AltGr (Ctrl+Alt on Windows) and
  macOS Option type characters and are offered;
- for a key another stage took: a key binding, a focused button's Space or
  Enter, scrolling, or `App.on_key` returning true.

Dead keys need nothing special. Where the platform shows the accent as a
composition, the composition is offered. Elsewhere the accented letter
arrives as committed text. Escape types nothing and still reaches
`App.on_key`. During a composition the input method handles it.

Setting `App.on_unfocused_text` keeps the window's native text input on
while nothing is focused, so the first character and a composition arrive
at all. With an input method such as Japanese or Chinese switched on,
letters typed with nothing focused then go to it, as they would in any
native app that accepts typing. An app that leaves the callback nil runs
exactly as before.

Each window of a [multi-window app](multiwindow.md) has its own `App` and
its own callback, and hears the text typed in that window.

## Drivers and tests

The driver types with nothing focused through the same path a keyboard
uses, so an agent can test this:

```json
{"op":"input","kind":"text","text":"7"}
{"op":"input","kind":"preedit","text":"に"}
```

`--control-stdin` takes `text STRING` and `preedit STRING` lines, and a
[script](scripts.md) takes `type "7"`. Then read the result with
`{"op":"focus"}` (the field now has focus) and `inspect` (its text).

- `dagda/sdlhost/unfocused_text_test.odin`: claimed and declined text,
  insertion at the caret as `.Typing`, shortcuts, a key `on_key` took,
  AltGr, a modal, a claimed and a declined composition, and an app that did
  not opt in.
- `examples/grid-inspector/tests/e2e_grid_inspector.py`: typing on the
  grid edits the active cell, Enter enters it, Escape cancels it, and a
  composition is entered, all through real input from `--control-stdin`.

```sh
SDL_VIDEODRIVER=dummy python3 examples/grid-inspector/tests/e2e_grid_inspector.py
```
