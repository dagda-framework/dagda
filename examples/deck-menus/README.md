# Deck menus

Checked menu items (issue #126) and submenus (issue #134). See [docs/menu-checks.md](../../docs/menu-checks.md) and [docs/submenus.md](../../docs/submenus.md) for the contracts.

- **Design menu:** Light and Dark as mutually exclusive themes, plus an ordinary "Apply to All Slides" command.
- **Slide menu:** Layout ▸ with the current layout checked, and Arrange ▸ Align ▸ (Left, Center) three levels deep. Center has a shortcut.

The acceptance test covers both menus:
- Chooses themes and layouts by pointer, keyboard, shortcut and driver.
- Opens and closes submenus with hover, Right, Left and Escape.
- Checks `inspect` and screenshots each time.
- Types into the title field to show the menus never take its keyboard.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
```
