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
  - Brings the fixture to the front. If `NSRunningApplication.activate` is ignored (macOS 14 and later ignore it from a process that is not active), it sets the app's `AXFrontmost` through Accessibility.
  - Clicks and types with HID-tap `CGEvent`s. The click goes to the field's point in the content area, found from the window height, since the title bar is 28 points on macOS 15 and 32 on macOS 26. It moves the pointer onto the point before pressing: a press that jumps the pointer into the window gives SDL no mouse focus, and the click is dropped. Each attempt records the window under the click point (`click_attempts` in `result.json`).
  - Restores the original source afterwards.
- Writes `DIR/result.json` (per-case checks, preedit updates seen, commit), plus `trace.txt` and `stdout.txt`.
- Exit codes: 0 pass, 1 a check failed, 2 native input unavailable (reported, never a pass).

## In CI

- **macOS:** the `macos-native-ime` job in `linux-checks.yml` runs the probe on every PR, on the self-hosted macOS 26 runner when it is enabled for the run and on `macos-15` otherwise. Both ship Kotoeri, so it selects `com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese` and types with CGEvent.
- **Windows:** hosted images have no Japanese IME, and `Install-Language ja-JP` takes about 25 minutes. The Windows probe therefore runs only on request, via `native-ime-windows.yml`:

  ```
  gh workflow run native-ime-windows.yml --ref <branch> -f runner=<label> [-f install_language=true] [-f require_ime=true]
  ```

  The job summary reads PASSED, FAILED or UNAVAILABLE. UNAVAILABLE means no Japanese IME could be selected; it is not a pass.
- Normal Windows CI still runs the deterministic shaping, bidi, caret and IME-rect tests in the sdlhost suite, with `DAGDA_REQUIRE_SHAPING_FONTS=1`.

## IME rect on macOS

SDL's Cocoa backend answers `firstRectForCharacterRange` with the text-input rect and ignores the cursor offset. Kotoeri places its candidate panel from that rect. So under the `cocoa` video driver, the host sets a narrow rect on the caret's line band, starting at the IME-selected clause (or at the caret when nothing is selected). Other backends keep the field-wide rect plus the cursor offset.

The probe records input-method windows that appear while composing (`device.panels`, screen points) against the clause's screen x (`device.clause_screen_x`, which is app x plus the content origin), and checks that the panel is within 48 pt of the clause. On macOS 15, Kotoeri opens its candidate list on the first Space, so the `convert` case requires a panel. On macOS 26 the first Space converts the clause inline with no list, so only the `candidates` case (two Spaces) requires one; a panel that appears anyway is still checked.
