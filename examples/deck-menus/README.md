# Deck menus

Checked menu items (issue #126). See [docs/menu-checks.md](../../docs/menu-checks.md) for the contract.

The Design menu offers Light and Dark as mutually exclusive themes, and an ordinary "Apply to All Slides" command. The acceptance test chooses themes by pointer, keyboard, and driver, checks `inspect` and a screenshot each time, and types into the title field to show the menus never take its keyboard.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
```
