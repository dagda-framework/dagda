# Styled Text Fixture

Two-paragraph fixture demonstrating `sdlhost.App.styled_texts` across editable and read-only presentation modes:

- Paragraph 0 (left-aligned): `Café` (decomposed `e` + `U+0301` at the style boundary, bold 18pt gold with underline) followed by ` Big` (italic 34pt cyan).
- Paragraph 1 (right-aligned): `Right` (bold italic 20pt coral with underline).

## Run

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
```

Pass `--weights --present` to compare four rows of the same glyphs in
regular, bold, italic and bold italic. From the repository root:

```sh
./scripts/odin.sh build examples/styled-text -collection:dagda=. -out:build/styled-text
DAGDA_FONT=tests/fonts/adwaita/AdwaitaSans-Regular.ttf build/styled-text --weights --present --snap build/weights.png
```
