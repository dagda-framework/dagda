# Selectable read-only labels

Read-only `.Label` elements can opt into text selection and copy without turning into editable fields (#341). Labels that do not opt in keep their exact existing layout, painting, cursor, driver output, and zero per-frame overhead.

## Opting in

Pass the stable `Object_Id` values of selectable read-only labels in `sdlhost.App.selectable_text_targets`:

```odin
selectable := [?]dagda.Object_Id{ID_HEADING, ID_BODY}

app := sdlhost.App{
	// ...
	selectable_text_targets = selectable[:],
}
```

- **Borrowed storage.** Like `App.editable_text_targets`, keep the backing array alive until `sdlhost.run` returns and mutate it only on the host thread during view or canvas builds. `Object_Id(0)` is valid.
- **Ignored targets.** Non-`.Label` elements, missing IDs, editable fields (`App.editable_text_targets`), curved text paths (`App.text_paths`), and duplicate IDs are ignored.
- **Query helper.** `dagda.text_selectable(frame, id)` reports whether `id` resolved as a selectable read-only label in `frame`.

## User interactions

- **Cursor.** Hovering over a selectable label displays the text I-beam cursor when the app leaves cursor mode at `.Auto` (an explicit `App.cursor` override wins).
- **Pointer selection.**
  - Click sets a collapsed anchor inside the label; drag extends the selection across glyphs and lines.
  - Double-click selects a word (and dragging after the second click extends at word granularity).
  - Triple-click selects a paragraph (and dragging after the third click extends at paragraph granularity).
  - Shift+click extends the selection from the current anchor (including into another selectable label).
  - Clicking outside selectable labels, or focusing an editable field, clears the selection.
- **Keyboard.** While a selectable label has an active anchor or selection:
  - `Primary+C` (Cmd+C on macOS, Ctrl+C on Linux/Windows) copies the selected text to the clipboard.
  - `Primary+A` selects all text in the active label (or across the current selection).
  - `Shift+Left/Right/Up/Down`, `Shift+Home/End`, word-step (`Alt`/`Ctrl`+`Shift`+Left/Right), and paragraph/document-step chords extend the selection, crossing into adjacent selectable labels at boundaries.
- **Context menu.** Right-clicking a selectable label opens a context menu:
  - If the label has no app `Context_Menu`, Dagda opens a standalone menu with **Copy** (enabled when non-empty text is selected) and **Select All**.
  - If the label also has an app `Context_Menu` and non-empty text is selected, Dagda prepends **Copy** and a separator above the app's items (preserving the app's actions and menu layout).

## Cross-label selection

Dragging or Shift-extending across adjacent selectable labels selects across them in reading order (the order of `frame.elements`). Non-selectable labels between two selectable labels are skipped rather than copied. Copying joins the selected segments from each participating label with `"\n"`.

## Colours

Selection highlights use `Palette.field_selection` (and `Palette.field_selection_text` when configured, via `editing_field_palette`), painted behind the glyphs on the shared `Styled_Text_Layout` line boxes — matching editable field selection colours and rendering identically across Software and GPU backends at 1x and 2x.

## Driver & accessibility

- **`inspect`** emits `"selectable":true` on selectable read-only labels and omits the key everywhere else.
- **`text-selection`** and **`text-select`** read and set selection on selectable read-only labels using the same UTF-8 byte offsets as editable fields. For cross-label selection, `text-select` accepts an optional `"focus_id"` naming the second endpoint label (and `text-selection` includes `"focus_id"`, `"focus_start"`, and `"focus_end"` when a selection spans multiple labels).
- **Platform accessibility.** Selectable read-only labels expose `Accessibility_State.Selectable_Text` without claiming `Editable`:
  - **macOS (NSAccessibility):** exposes `AXSelectedText`, `AXSelectedTextRange`, and `AXNumberOfCharacters` on `AXStaticText` while keeping `AXValue` read-only.
  - **Linux (AT-SPI2):** exposes `ATSPI_STATE_SELECTABLE_TEXT`, `Text.GetNSelections`, `Text.GetSelection`, `AddSelection`/`SetSelection`/`RemoveSelection`, and `TextSelectionChanged` signals.
  - **Windows (UI Automation):** exposes `ITextProvider` selection ranges (`SupportedTextSelection_Single`) while keeping the element read-only.

## Shared styled-text hit-test helper (`dagda/sdlhost/text_hit.odin`)

Hit-testing for read-only labels and editable fields shares one layout and hit-test helper in [dagda/sdlhost/text_hit.odin](../dagda/sdlhost/text_hit.odin), built directly on the shared `Styled_Text_Layout` engine ([styled-text.md](styled-text.md)). It is intentionally independent of selection state so inline links and mentions (#342) can reuse it for link clicks and hover cursors:

- `Text_Hit`:
  - `offset`: nearest grapheme cluster byte boundary in `layout.committed` (for carets and selection).
  - `affinity`: bidi caret affinity when shaped.
  - `run_index`, `line_index`: indices into `layout.runs` and `layout.lines` (`-1` when absent).
  - `inside_run`: `true` only when the query point falls strictly inside a laid-out run's painted box `[run.x, run.x + run.width) × [line.y, line.y + line.height)` (not in margins, empty lines, or past-the-end padding).
  - `char_offset`: starting UTF-8 byte offset of the grapheme cluster directly under the point when `inside_run` is `true` — never rounded past the trailing edge of the final glyph, so hovering or clicking the right half of the last character in a link span `[start, end)` still yields `char_offset < end`.
- `label_build_styled_layout(font, frame, el, style, base_color, ...) -> Styled_Text_Layout`: builds the measured layout matching `label_draw` so painting, hit-testing, selection, and link hover always agree.
- `styled_layout_hit_test_line_detail(layout, font, line_idx, target_rel_x) -> Text_Hit`: line-level hit-test returning full `Text_Hit`.
- `styled_layout_hit_test_detail(layout, font, scroll_x, scroll_y, point_x, point_y) -> Text_Hit`: window-coordinate hit-test against a laid-out `Styled_Text_Layout`.
- `text_hit_test_element(font, frame, el, point_x, point_y, scroll_x, scroll_y, is_editable, multiline) -> (Text_Hit, bool)`: convenience entry point for both read-only labels (`is_editable = false`) and editable fields (`is_editable = true`).

## Example and verification

See [examples/label-selection](../examples/label-selection/) for selectable plain and styled read-only labels, cross-label selection across a non-selectable divider label, context menu copy, and a paste target field:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/label-selection/tests/e2e_label_selection.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/label-selection/tests/e2e_label_selection.py
```
