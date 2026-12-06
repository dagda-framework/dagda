# Styled edit

Formatting transactions on an editable field with app-owned style runs (issue #102). The app publishes its spans and paragraph alignment to Dagda's styled text layout (#101), and Dagda supplies the editing session.

```sh
./scripts/odin.sh run examples/styled-edit -collection:dagda=.
```

The field starts as "Sales grew 20%" with only "20%" bold.

1. Select "grew 20%" backward. **Bold** shows mixed.
2. Click **Bold**: the whole selection becomes bold and stays selected.
3. Press primary+Z to restore the original spans, and primary+Shift+Z to redo.

**Center** aligns the caret's paragraph. Return and Backspace split and join paragraphs. **Italic Sales** changes styles only, so it can be used during an IME composition.

- `model.odin` holds the runs, paragraphs, typing policy and history, with unit tests in `model_test.odin`.
- `main.odin` connects the model to Dagda's events.
- See [docs/styled-editing.md](../../docs/styled-editing.md) for the contract.

```sh
./scripts/odin.sh test examples/styled-edit -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-edit/tests/e2e_styled_edit.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-edit/tests/e2e_styled_edit.py
```
