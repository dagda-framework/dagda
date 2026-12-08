# Field context menu

An editable field's own context menu, merged with the spelling menu and opened where the pointer or the caret is (issue #276). See [Editable fields](../../docs/object-context-menus.md#editable-fields).

- **Fields:** a single-line title and a multiline body, both spell-checked, with the issue's configuration: `editable_text_targets`, `spell_check.targets` and a `Context_Menu` each, and no `context_menu_focus_targets`.
- **Menu:** Cut, Copy, Paste, Bold (a checked item), Format (a submenu with Upper Case and Lower Case) and Look Up (disabled). On a misspelled word, the suggestions, Ignore and Add to Dictionary come first.
- **Word commands:** Upper Case and Lower Case change the word the menu was opened on, read with `sdlhost.current_context_menu_text()`.
- **Output:** the app prints each command with the field, offset and word it was opened on, each commit, each selection and each composition change.

The acceptance test drives the real window over `--control-stdin` and a separate `dagda-client` on the dummy and offscreen drivers. It covers:
- the combined menu from a right-click, with its separators, check, submenu and disabled row;
- the caret moving to the click, and a selection that contains the click being kept;
- Shift+F10 and the Menu key, a suggestion and a submenu command from the keyboard;
- a right-click on a correct word of the field without focus, which takes focus and the caret so its command edits that field;
- an IME composition that blocks the keys and every right-click menu on both fields, keeping its caret;
- driver discovery, a driver Shift+F10 and driver invocations of a suggestion and of an app item.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/field-menu/tests/e2e_field_menu.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/field-menu/tests/e2e_field_menu.py
```
