# Disabled buttons

A toolbar whose Undo and Redo are disabled while there is nothing to undo or
redo, and whose Add is disabled once the list is full. Each stays one
`.Button` with the same ID; the view only sets its `disabled` field. Redo has
a `Button_Style` with its own `disabled_fill`. See
[docs/disabled-buttons.md](../../docs/disabled-buttons.md).

```sh
./scripts/odin.sh build examples/disabled-buttons -collection:dagda=. -out:build/disabled-buttons
./build/disabled-buttons --snap build/disabled-buttons.png
SDL_VIDEODRIVER=dummy python3 examples/disabled-buttons/tests/e2e_disabled_buttons.py
```
