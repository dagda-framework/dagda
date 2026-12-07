# Object menus

Keyboard context menus for objects an app selects on a canvas (issue #265). See [docs/object-context-menus.md](../../docs/object-context-menus.md) for the contract.

- **Canvas:** a text box and a picture. Clicking an object selects it and draws a selection frame; keyboard focus stays on the canvas surface, which Tab reaches.
- **Menus:** the picture has Cut, a disabled Lock, and Arrange ▸ (Bring to Front, Send to Back); the text box has Edit Text; the notes field has its own Clear Notes.
- **Toolbar:** Delete picture removes a menu target; Key menus turns `App.context_menu_target` off and on.

The acceptance test drives the window over `--control-stdin` and a separate `dagda-client` over `--socket`:
- Opens the selected picture's menu with Shift+F10 and the Menu key, at the picture's top-left corner, and checks the painted highlight.
- Navigates past the disabled row into the submenu and runs a command once.
- Closes with Escape and checks the canvas keeps focus and the picture stays selected.
- Sends the keys through the driver's `input` op and invokes commands by ID.
- Deletes the target while its menu is open, opts out, and checks the notes field's own menu and IME composition keep precedence.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
```
