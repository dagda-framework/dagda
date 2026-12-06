# Undo chord

The built-in Undo chord in tooltips and menu rows (issue #127). See the Undo section of [docs/tooltips.md](../../docs/tooltips.md) for the contract.

A toolbar Undo button's tooltip names Edit > Undo, which is bound to `Standard_Shortcut.Undo` for display. The acceptance test checks the chord in `inspect` and on screen, then shows that one primary+Z press undoes exactly once by the host's existing route: the focused field first, `App.on_undo` outside it, nothing while a menu is open or a composition is active. It also checks that the Undo command still activates once from the toolbar, the menu, and a driver.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/undo-chord/tests/e2e_undo_chord.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/undo-chord/tests/e2e_undo_chord.py
```
