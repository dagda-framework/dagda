# Object context menus from the keyboard

Shift+F10 and the Menu key open the context menu of the element with keyboard focus: a focused editable field or a focused control with a `sdlhost.Context_Menu`. A canvas editor also keeps a selection of its own, such as a picture or a text box selected by its border with no text caret, while focus stays on the canvas. `App.context_menu_target` lets the app say which element's menu those keys open then.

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

1. With the caret in a misspelled word, the [spelling menu](spelling.md) opens.
2. A focused editable field or control with its own `Context_Menu` opens that menu. The app is not asked.
3. Otherwise `App.context_menu_target` is asked.

During an IME composition neither key opens a menu or asks the app.

## Drivers

Drivers reach the same resolution by sending the keys through the input op, then read the open popup with `inspect` (open items have real bounds) and close it with Escape:

```sh
./build/dagda-client "$SOCK" raw '{"op":"input","kind":"key","key":"shift+f10"}'   # or "menu"
./build/dagda-client "$SOCK" inspect picture.cut                                    # bounds at the picture's corner
./build/dagda-client "$SOCK" raw '{"op":"input","kind":"key","key":"escape"}'
```

Context menu commands stay invokable by ID whether their menu is open or not (`invoke <id> activate`, `.Driver` origin).

## Example and acceptance test

[examples/object-menu](../examples/object-menu/) has a slide canvas with a text box and a picture, a notes field with its own menu, and toolbar buttons to delete the picture and turn the keyboard object menus off:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
```
