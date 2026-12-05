# Chrome Focus Example

Demonstrates `sdlhost.App.keep_text_focus_on_press`, letting an application keep live text focus (caret, directional selection, and active IME preedit) when the user clicks app chrome such as a bottom status bar or toolbar button.

## What is in the window

- **Primary field** (`id=1`): editable field starting with `abcd`.
- **Secondary field** (`id=2`): editable field starting with `second`.
- **Status bar region** (`y >= 440` on the `960×540` canvas): contains empty bar space on the left (`x < 380`), a status label, and an actionable **Toggle** button (`id=3`).
- `app_keep_focus` implements the app-owned region policy (`hit.point.y >= 440`): clicks inside the bar suppress text blur while still activating the button locally; clicks outside the bar blur the focused field; clicks in the other editable field follow existing field-switch and IME rules.

## Run

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/chrome-focus/tests/e2e_chrome_focus.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/chrome-focus/tests/e2e_chrome_focus.py
```
