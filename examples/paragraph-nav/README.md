# Paragraph navigation

Ctrl+Up/Down (Option+Up/Down on macOS) move by hard paragraph in editable text, and Shift extends the selection (issue #270). See the paragraph rows in [docs/multiline-text.md](../../docs/multiline-text.md#word-movement-and-word-deletion).

- **Fields:**
  - notes: plain multiline, soft-wrapped in a narrow box;
  - body: styled multiline, with bold, larger and italic spans;
  - title: single-line;
  - a bidi field: Latin, Arabic and Hebrew paragraphs.
- **Output:** the app prints each directional selection it observes (`App.on_text_selection`), each composition change, and any key that reaches `App.on_key`. A consumed chord never should.

The acceptance test drives the real window over `--control-stdin` and a separate `dagda-client` on the dummy and offscreen drivers. It covers:
- the issue's example, Ctrl+Shift+Up from mid-paragraph;
- soft wraps that don't count;
- the end of text in the last paragraph;
- styled, single-line and right-to-left paragraphs in logical order;
- the same chords through the driver `input` op;
- an IME composition that blocks them.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py
```
