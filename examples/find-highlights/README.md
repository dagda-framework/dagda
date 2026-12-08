# Find highlights

A find bar (#291). Every match of the query in the search field is highlighted with `Text_Style.background`, in a read-only notes label and in an unfocused editable slide field. The current match is orange, the others yellow, and the match text is dark so it stays readable on both. Typing in the search field updates the highlights on each keystroke. **Next** moves the current match without taking focus from the search field (`App.keep_text_focus_on_press`).

Highlights never change layout, so the spans are rebuilt on every change at no measuring cost. See [docs/styled-text.md](../../docs/styled-text.md#highlights-background-colour).

```sh
./scripts/odin.sh build examples/find-highlights -collection:dagda=. -out:build/find-highlights
./build/find-highlights
```

## Test

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/find-highlights/tests/e2e_find_highlights.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/find-highlights/tests/e2e_find_highlights.py
```

`dagda verify examples/find-highlights` passes. Built with `--define VERIFY_LOW_CONTRAST=true`, the match text keeps the default colour and `verify` reports `text_contrast` where it is unreadable on the yellow highlight (`tests/verify/verify_test.py` checks both).
