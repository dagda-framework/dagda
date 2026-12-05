# Bullet Text Example

Demonstrates Dagda's opt-in multiline Tab/Shift+Tab editing (`App.tab_text_targets`) and pre-commit edit hook (`App.on_text_before_commit`) while keeping all bullet-list policy inside the application.

## What is in the window

- **Bullet body** (`id=1`): multiline editable field opted into `tab_text_targets` and bullet transforms in `on_text_before_commit`.
  - Pressing `Return` on `- a` continues with `- a\n- ` and places the caret after the new marker.
  - Pressing `Return` on an empty bullet (`- `) removes the marker and leaves an empty line.
  - Pressing `Tab` indents touched lines by two spaces (`  - a`) without moving focus.
  - Pressing `Shift+Tab` dedents touched lines by two spaces without moving focus (and refuses at level 0 with no commit).
  - Pasting a newline (`.Paste`) or committing via IME (`.IME_Commit`) stays distinct from `.Return`.
- **Plain multiline** (`id=2`): multiline editable field not listed in `tab_text_targets`. `Tab` moves focus; `Return` inserts a plain newline.
- **Single-line title** (`id=3`): single-line editable field. `Tab` moves focus; `Return` is ignored.
- **Clear button** (`id=4`): ordinary Tab stop.

## Run

```sh
./scripts/odin.sh test examples/bullet-text -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/bullet-text/tests/e2e_bullet_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/bullet-text/tests/e2e_bullet_text.py
```
