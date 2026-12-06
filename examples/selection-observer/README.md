# Selection observer

A formatting toolbar that follows the selection in an editable field.

```sh
./scripts/odin.sh run examples/selection-observer -collection:dagda=.
```

Select part of the headline with the mouse or with Shift+arrows. The toolbar status (`Selected 14-6`, `Caret 7`, `No selection`) changes with every selection or caret move, before anything is typed. Clicking **Bold** keeps the field focused, and its command reads the same selection.

The app sets `App.on_text_selection`, stores the `sdlhost.Text_Selection` it receives, and returns true so the toolbar repaints. See [Selection for formatting commands](../../docs/multiline-text.md#selection-for-formatting-commands) for the contract.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
```
