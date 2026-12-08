# Styled text layout

Applications can supply inline character formatting (bold, italic, underline, font size, and colour) on grapheme-aligned committed UTF-8 byte ranges plus horizontal alignment per hard-break paragraph (`\n`-separated). Dagda lays out both editable fields and read-only presentation labels through one shared measured layout engine so glyph placement, hit-testing, caret geometry, selection bounds, scrolling, and IME candidate positioning always agree.

Fields omitted from `sdlhost.App.styled_texts` (or entries with no valid spans and no valid paragraph alignments) keep their exact plain-field layout and appearance.

## API

```odin
spans := [?]dagda.Text_Style_Span{
	{start = 0, end = 6, style = {bold = true, underline = true, font_size = 18, color = dagda.Color{255, 210, 90, 255}}},
	{start = 6, end = 10, style = {italic = true, font_size = 34, color = dagda.Color{110, 220, 255, 255}}},
}
aligns := [?]dagda.Text_Paragraph_Align{
	{paragraph = 0, align = .Left},
	{paragraph = 1, align = .Right},
}
styled := [?]dagda.Styled_Text_Entry{
	{id = BODY_ID, spans = spans[:], paragraph_aligns = aligns[:]},
}

app := sdlhost.App{
	// ...
	styled_texts = styled[:],
}
```

- **`dagda.Text_Style`**: optional (`Maybe`) `bold`, `italic`, `underline`, `font_size`, `color`, and `font_family` (see [font-families.md](font-families.md)). Omitted (`nil`) fields inherit the field's default style. `font_size` is in logical points (canvas units for a canvas frame, scaled by the canvas transform; window points for a flow frame).
- **`dagda.Text_Style_Span`**: applies `style` to committed UTF-8 byte range `[start, end)`. When multiple valid spans overlap, later spans override earlier spans field-by-field (only explicit non-`nil` fields override).
- **`dagda.Text_Paragraph_Align`**: sets horizontal alignment (`.Left`, `.Center`, `.Right`) for 0-based hard-break paragraph `paragraph`. Later valid entries for the same paragraph win.
- **`dagda.Styled_Text_Entry`**: binds `spans` and `paragraph_aligns` to a stable `Label` element ID (editable or read-only). Leaving both slices empty leaves a slot unbound (`Object_Id(0)` is valid).

- **`dagda.Paragraph_Indent`** (in the separate `App.paragraph_indents` table, #263): per-paragraph `left` indent and `first_line` indent in logical points for the same fields. Every wrapped line starts at `left`; the first line starts at `left + first_line`, so a negative `first_line` is a hanging indent (36pt left with −18pt first-line puts a bullet at 18pt and wrapped lines at 36pt). `Styled_Text_Entry` itself is unchanged, so its existing positional literals keep compiling. Entries are keyed by element ID and 0-based paragraph index; later valid entries win, invalid ones (negative paragraph or left, non-finite) are ignored, and the first line's total is clamped to the text area. For RTL paragraphs the indent mirrors to the right (inline-start) side. Geometry is resolved from the table at every layout — caret, selection, hit-testing, soft wrap, IME composition and `dagda verify` measurement share it — so an indent-only update at the same text revision takes effect on the next rebuild.

  Ownership and stability: the table is borrowed like `App.styled_texts` (keep the backing array until `sdlhost.run` returns, refresh only from the host-thread builder). The host tracks paragraphs by index only: values round-trip unchanged through edits that do not renumber that paragraph, and an app that inserts or deletes paragraphs before one reassigns the indices itself on its next rebuild.

- **`dagda.Paragraph_Tabs`** (in the separate `App.paragraph_tab_stops` table, #263 part 2): tab stops for one paragraph: a list of `dagda.Tab_Stop{position, align, decimal}` in logical points from the inline-start edge of the paragraph's indented line box (the right edge for RTL), plus a `default_interval` laying out fallback stops at its multiples. Alignments: `.Left` starts the following field at the stop, `.Center` centers it, `.Right` ends it, `.Decimal` puts the field's decimal separator (the stop's `decimal` rune, `.` by default) at the stop — so `Q3\t€48k` with a right stop at 300 ends `€48k` at 300pt in any font. A tab advances to the smallest positive stop, paints no glyph, and wraps with the paragraph. Same ownership, indexing, validity and stability rules as `Paragraph_Indent`.

## Storage lifetime

`App.styled_texts`, each entry's `spans` slice, and each entry's `paragraph_aligns` slice follow Dagda's slice-borrowing contract:

- `sdlhost.run` copies the top-level slice descriptor at startup and reads the backing arrays on the host thread during rebuilds.
- Keep the backing arrays valid until `sdlhost.run` returns, and mutate them only from the host-thread view or canvas builder.
- On each rebuild, the host validates and copies active spans and paragraph alignments into frame-owned storage (`Frame.styled_texts`). If allocation fails while resolving the table, `host_rebuild_frame` returns `false` through the normal failed-rebuild path.

## Invalid-range behavior

Invalid entries are ignored deterministically without crashing or partially styling a grapheme:

- A span is ignored if `start < 0`, `start >= end`, `end > len(text)`, `text` is invalid UTF-8, either `start` or `end` does not lie on a grapheme cluster boundary (for example splitting a decomposed sequence like `e` + `U+0301`), or no valid style field remains after dropping non-positive/non-finite `font_size`.
- A paragraph alignment is ignored if `paragraph < 0`, `paragraph >= line_count(text)`, or `align` is not a valid `Label_H_Align`.
- Non-`Label` elements, missing IDs, and duplicate entries after the first valid entry for an ID are ignored.

## Document styles vs. transient IME decorations

Document styles apply only to committed UTF-8 text. An active IME composition replaces the selected committed range visually with a single transient preedit run rendered with its own preedit background and IME underline; it never mutates or inherits document underlines or colours.

## Fixture and verification

See [examples/styled-text](../examples/styled-text/) for a two-paragraph fixture with mixed font sizes, Left/Right paragraph alignment, and a decomposed grapheme (`e` + `U+0301`) at a style boundary:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
```
