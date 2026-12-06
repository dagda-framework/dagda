# Native Japanese IME verification for shaped text (#183)

`e2e_shaped_text.py` injects SDL preedit events. That is automated coverage
only. This protocol checks the real OS input method.

## Fixture

- Entry point: `examples/shaped-text`.
  - Linux/macOS: `./scripts/odin.sh build examples/shaped-text -collection:dagda=. -out:shaped-text`.
  - Windows: `odin build examples/shaped-text -collection:dagda=. -out:shaped-text.exe`, with SDL3/FreeType `LIB`/`PATH` as in CI.
- Run it **without** `--control-stdin`; that flag detaches native IME.
  `--socket PATH` is fine.
- Starting text: `Hi مرحبا é ` (Latin, Arabic, then `e` + U+0301, then a space).
  - UTF-8 hex: `486920d985d8b1d8add8a8d8a72065cc8120`.
- Stdout lines:
  - `READY field=1 click=880,156 initial_hex=…`. The click point is in window points, inside the field to the right of the text, so it puts the caret at the end (byte 18).
  - `COMPOSITION start|end field=1`.
  - `COMMIT text_hex=…`.

## IME anchor and caret

Set `DAGDA_EDIT_TRACE=<file>` (or `-` for stdout). Each frame whose editing state changed appends:

    EDIT seq=N field=1 focused=true composing=true text_hex=… caret=18 anchor=18
         preedit_hex=… preedit_cursor=R preedit_len=R caret_x=X ime=x,y,w,h ime_cursor=C

- `ime` and `ime_cursor` are what `SDL_GetTextInputArea` returns, i.e. what the host gave the OS IME.
- The candidate window should appear at window x `ime.x + ime_cursor`. That always equals `caret_x`, the right edge of the preedit's caret position.
- For the single-line field, the y band is the field: `ime=60,120,840,72`.

## Expected results

| Case | Keys (Japanese input, Romaji) | Preedit | Commit appended |
| --- | --- | --- | --- |
| kana | `n i h o n g o` Return | grows: に → にh → にほ → … → にほんご, underlined, right of `é ` | `にほんご` |
| convert | `n i h o n g o` Space Return | にほんご, then the candidate (`日本語` expected) | the chosen candidate |

At every step during composition:

- The caret and IME anchor sit at the preedit cursor.
- The Arabic word stays joined and right-to-left.
- `é` stays one cluster.

After the commit:

- `composing=false`.
- The caret is at the end of the text (byte 30 after にほんご).

Then check these visually:

- Left arrow walks visually through the text: through the Arabic word, the logical offset increases as the caret moves left.
- Shift+Left selects.
- Clicking between `e` and the accent is impossible: the caret snaps to a cluster edge.

## Automated native probe

`python examples/shaped-text/tests/native_ime_probe.py --out DIR [--binary PATH]`

- **Windows:**
  - Finds the window.
  - Sends `WM_INPUTLANGCHANGEREQUEST` to layout `0x04110411` and opens the IME (`IMC_SETOPENSTATUS`, then `VK_IME_ON`).
  - Clicks the field and types with `keybd_event`.
  - Reports the actual layout and open status.
- **macOS:**
  - Compiles `macos_ime_keys.swift`.
  - Selects `com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese` via TIS and reports the actual `TISInputSourceID`.
  - Clicks and types with HID-tap `CGEvent`s.
  - Restores the original source afterwards.
- Writes `DIR/result.json` (per-case checks, preedit updates seen, commit), plus `trace.txt` and `stdout.txt`.
- Exit codes: 0 pass, 1 a check failed, 2 native input unavailable (reported, never a pass).
