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

## IME anchor, caret and preedit geometry

Set `DAGDA_EDIT_TRACE=<file>` (or `-` for stdout). Each frame whose editing state changed appends:

    EDIT seq=N field=1 focused=true composing=true text_hex=… caret=18 anchor=18
         preedit_hex=… preedit_sel_start=S preedit_sel_len=L preedit_caret=R
         caret_x=X ime=x,y,w,h ime_cursor=C preedit_clusters=x0:x1,… preedit_sel_x=x0:x1

- **`preedit_sel_start`/`preedit_sel_len`:** SDL's `TEXT_EDITING` start/length, i.e. the range the input method marks inside the preedit (the clause being converted). `-1` means unset.
- **`preedit_caret`:** the rune where the host draws the caret and anchors the IME.
  - With a selection set, it is `start + length`, the end of the selected clause.
  - Without one, it is the end of the preedit.
  - So `日本語版` with start 0 and length 4 puts the caret at the end.
- **`caret_x`** equals `ime.x + ime_cursor`, which is what `SDL_GetTextInputArea` reports to the OS.
- **`preedit_clusters`:** window-x extents of every preedit grapheme, in logical order.
- **`preedit_sel_x`:** the extent of the selected clause.
- Both come from the same shaped line that paints the preedit, so the caret is always one of the cluster edges.

## Expected results

| Case | Keys (Japanese input, Romaji) | Accept | Commit appended |
| --- | --- | --- | --- |
| compose | `n i h o n g o` | Return, repeated until committed (at most 3) | the candidate shown before Return |
| convert | `n i h o n g o` Space | Return, repeated until committed (at most 3) | the candidate shown before Return |

The commit is not hard-coded. Live conversion and the user dictionary decide it, e.g. `日本語` (macOS live conversion) or `にほんご`.

On every composing frame:

- The caret and IME anchor sit on a preedit cluster edge, at the end of the IME-selected clause.
- Cluster extents run contiguously left to right from the insertion point.
- The Arabic word stays joined and right-to-left.
- `é` stays one cluster.

After the commit:

- Exactly one `COMMIT` has been emitted, equal to the starting text plus the shown candidate.
- `composing=false`, and the caret is at the end of the text.

Then check these visually:

- Left arrow walks visually: through the Arabic word, the logical offset increases as the caret moves left.
- Shift+Left selects.
- The caret never lands between `e` and the accent.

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
