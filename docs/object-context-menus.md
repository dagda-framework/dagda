# Object context menus from the keyboard

Shift+F10 and the Menu key open the context menu of the element with keyboard focus: a focused editable field or a focused control with a `sdlhost.Context_Menu`. An editable field's menu opens where the pointer or the caret is and acts there; see [Editable fields](#editable-fields).
 A canvas editor also keeps a selection of its own, such as a picture or a text box selected by its border with no text caret, while focus stays on the canvas. `App.context_menu_target` lets the app say which element's menu those keys open then.

## API

```odin
context_menu_target :: proc(data: rawptr, focused_id: dagda.Object_Id, has_focus: bool) -> (dagda.Object_Id, bool) {
	s := (^State)(data)
	return s.selected, s.has_selection
}

app := sdlhost.App{
	// ...
	context_menus       = state.contexts[:], // one Context_Menu per object, as for right-click
	context_menu_target = context_menu_target,
}
```

- **When it is asked**: on a non-repeat Shift+F10 or Menu key-down (no Alt, Ctrl or Command) with every popup closed, no IME composition and no file dialog pending, and only when keyboard focus has no context menu of its own. `focused_id` and `has_focus` name the focused editable field or control; `sdlhost.current_focus_path()` also works inside the callback.
- **Opting out**: return `ok = false`. The key then does exactly what it did without the callback. An app can opt out per press, for example when focus is on a toolbar rather than the canvas.
- **What opens**: the `Context_Menu` whose `target_id` is the answer, with its top-left corner at the target's top-left corner (kept inside the window) and its first enabled item highlighted. Keyboard navigation, submenus, checked items, shortcuts and driver `inspect` are the same as for a right-click menu. Choosing a command reaches `App.handle` with `.Local` origin.
- **Nothing opens**, and the key is not consumed, when the answer has no `Context_Menu`, is not in the current frame, or lies outside an active modal scope.
- **Focus and selection**: opening never moves keyboard focus, never touches the focused text session, and never changes the app's selection. Escape closes the menu and leaves all three as they were.
- **Removed targets**: if the target leaves the frame or its binding goes on a rebuild, the open menu closes, as a right-click menu does.

## Precedence

1. A focused editable field with its own `Context_Menu` opens that menu below the caret. With the caret in a misspelled word, the [spelling](spelling.md) rows come first in the same menu.
2. With the caret in a misspelled word of a field without its own menu, the spelling menu opens alone.
3. A focused control with its own `Context_Menu` opens that menu. The app is not asked.
4. Otherwise `App.context_menu_target` is asked.

During an IME composition neither key opens a menu or asks the app.

## Editable fields

A `Context_Menu` bound to an editable field (#276) acts where it was opened, so Cut, Copy, Bold and the like apply to the spot the person pointed at, not to an unrelated caret.

- **Secondary click in the focused field.**
  - A click inside the selection keeps the selection.
  - Anywhere else, the caret moves to the click (the selection collapses) before the menu opens at the pointer.
- **Secondary click in a field without text focus.** It depends on the kind of field:
  - A *document field* is spell-checked (in `App.spell_check.targets`) or listed in `App.context_menu_focus_targets`. It takes text focus with the caret at the click, then its menu opens, so its commands edit that field and not the one that had focus.
  - Any other editable field with a `Context_Menu` is a *slide row*: its menu opens at the pointer while text focus, caret, selection and any composition stay with the field being edited, as in [examples/slide-menu](../examples/slide-menu/).
- **Shift+F10 or the Menu key** in the focused field open its menu just below the caret, inside the field, with the first enabled row highlighted.
- **Misspelled words.** In a spell-checked field, the menu starts with the spelling rows: up to `max_suggestions` suggestions (or "No suggestions"), a separator, **Ignore** and **Add to Dictionary**. A second separator follows, then the field's own items with their submenus, check marks, disabled rows and shortcuts. Spelling rows behave as in the spelling menu, including revalidation. Every other row reaches `App.handle` / `App.action_controls` exactly as from the field's menu alone. The menu closes when the field's text, version or focus changes.
- **What was clicked.** While the menu is open, and while `App.handle` runs for a row chosen from it, `sdlhost.current_context_menu_text()` reports the field and the byte offset into its committed text, as it was when the menu opened. `ok` is false for any other menu, outside host callbacks and on other threads. For a slide row's menu, `field_id` differs from `current_text_command_state().field_id`.

```odin
Context_Menu_Text :: struct {
	field_id:   dagda.Object_Id,
	offset:     int,  // the click, or the caret (selection start) for the keys
	word_start: int,  // the word at offset, when has_word
	word_end:   int,
	has_word:   bool,
	misspelled: bool, // the menu starts with spelling rows
	pointer:    bool, // false: Shift+F10 or the Menu key
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if at, ok := sdlhost.current_context_menu_text(); ok && id == UPPER_CASE_ID {
		return upper_case_word(data, at.field_id, at.word_start, at.word_end)
	}
	// ...
}
```

- **IME.** While a field composes, Shift+F10 and the Menu key open nothing. A secondary click on the composing field, or on any document field, opens no menu at all and changes nothing: the composition, caret and selection stay. A slide row elsewhere still opens its menu and leaves the composition alone, as before.
- **Drivers.** Spelling rows of an open combined menu are elements with roles `spelling.suggestion`, `spelling.none`, `spelling.ignore` and `spelling.add`. Their IDs last only as long as that menu. The field's own items are listed by their app IDs, open or not. Invoking a row does what choosing it does.

[examples/field-menu](../examples/field-menu/) shows all of this with two spell-checked document fields.

## Drivers

Drivers reach the same resolution by sending the keys through the input op, then read the open popup with `inspect` (open items have real bounds) and close it with Escape:

```sh
./build/dagda-client "$SOCK" raw '{"op":"input","kind":"key","key":"shift+f10"}'   # or "menu"
./build/dagda-client "$SOCK" inspect picture.cut                                    # bounds at the picture's corner
./build/dagda-client "$SOCK" raw '{"op":"input","kind":"key","key":"escape"}'
```

Context menu commands stay invokable by ID whether their menu is open or not (`invoke <id> activate`, `.Driver` origin).

## Examples and acceptance tests

[examples/field-menu](../examples/field-menu/) is the editable-field menu. Its test drives the pointer, the keyboard, IME and the driver:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/field-menu/tests/e2e_field_menu.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/field-menu/tests/e2e_field_menu.py
```

[examples/object-menu](../examples/object-menu/) has a slide canvas with a text box and a picture, a notes field with its own menu, and toolbar buttons to delete the picture and turn the keyboard object menus off:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
```
