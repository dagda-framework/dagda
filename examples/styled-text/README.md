# Styled Text Fixture

Two-paragraph fixture demonstrating `sdlhost.App.styled_texts` across editable and read-only presentation modes:

- Paragraph 0 (left-aligned): `Café` (decomposed `e` + `U+0301` at the style boundary, bold 18pt gold with underline) followed by ` Big` (italic 34pt cyan).
- Paragraph 1 (right-aligned): `Right` (bold italic 20pt coral with underline).

## Run

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
```
