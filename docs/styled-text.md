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

- **`dagda.Text_Style`**: optional (`Maybe`) `bold`, `italic`, `underline`, `font_size`, `color`, `font_family` (see [font-families.md](font-families.md)), and `background` (a highlight, see [Highlights](#highlights-background-colour)). Omitted (`nil`) fields inherit the field's default style. `font_size` is in logical points (canvas units for a canvas frame, scaled by the canvas transform; window points for a flow frame).
- **`dagda.Text_Style_Span`**: applies `style` to committed UTF-8 byte range `[start, end)`. When multiple valid spans overlap, later spans override earlier spans field-by-field (only explicit non-`nil` fields override).
- **`dagda.Text_Paragraph_Align`**: sets horizontal alignment (`.Left`, `.Center`, `.Right`) for 0-based hard-break paragraph `paragraph`. Later valid entries for the same paragraph win.
- **`dagda.Styled_Text_Entry`**: binds `spans` and `paragraph_aligns` to a stable `Label` element ID (editable or read-only). Leaving both slices empty leaves a slot unbound (`Object_Id(0)` is valid).

- **`dagda.Paragraph_Indent`** (in the separate `App.paragraph_indents` table, #263): per-paragraph `left` indent and `first_line` indent in logical points for the same fields. Every wrapped line starts at `left`; the first line starts at `left + first_line`, so a negative `first_line` is a hanging indent (36pt left with −18pt first-line puts a bullet at 18pt and wrapped lines at 36pt). `Styled_Text_Entry` itself is unchanged, so its existing positional literals keep compiling. Entries are keyed by element ID and 0-based paragraph index; later valid entries win, invalid ones (negative paragraph or left, non-finite) are ignored, and the first line's total is clamped to the text area. For RTL paragraphs the indent mirrors to the right (inline-start) side. Geometry is resolved from the table at every layout — caret, selection, hit-testing, soft wrap, IME composition and `dagda verify` measurement share it — so an indent-only update at the same text revision takes effect on the next rebuild.

  Ownership and stability: the table is borrowed like `App.styled_texts` (keep the backing array until `sdlhost.run` returns, refresh only from the host-thread builder). The host tracks paragraphs by index only: values round-trip unchanged through edits that do not renumber that paragraph, and an app that inserts or deletes paragraphs before one reassigns the indices itself on its next rebuild.

- **`dagda.Paragraph_Tabs`** (in the separate `App.paragraph_tab_stops` table, #263 part 2): tab stops for one paragraph: a list of `dagda.Tab_Stop{position, align, decimal}` in logical points from the inline-start edge of the paragraph's indented line box (the right edge for RTL), plus a `default_interval` laying out fallback stops at its multiples. Alignments: `.Left` starts the following field at the stop, `.Center` centers it, `.Right` ends it, `.Decimal` puts the field's decimal separator (the stop's `decimal` rune, `.` by default) at the stop — so `Q3\t€48k` with a right stop at 300 ends `€48k` at 300pt in any font. A tab advances to the smallest positive stop, paints no glyph, and wraps with the paragraph. Same ownership, indexing, validity and stability rules as `Paragraph_Indent`.

## Highlights (background colour)

`Text_Style.background` (#291) paints a colour behind a run's glyphs: every match of a search while the search field keeps focus, the current match in another field, or a highlighter pen. It works in editable fields (focused or not) and read-only labels.

```odin
spans := [?]dagda.Text_Style_Span{
	{start = 21, end = 28, style = {background = dagda.Color{255, 150, 50, 255}, color = dagda.Color{20, 20, 20, 255}}}, // current match
	{start = 67, end = 74, style = {background = dagda.Color{255, 226, 92, 255}, color = dagda.Color{20, 20, 20, 255}}}, // other match
}
```

- **Never changes layout.** Wrapping, glyph positions, hit-testing, the caret and IME placement are identical with and without backgrounds, and the text is not remeasured when only highlights change. An app can rebuild its highlight spans on every rebuild, for example on each keystroke in a find field. A span that sets only `background` is not a glyph-style boundary at all: glyph layout skips it, so thousands of disjoint matches add no work to the layout walk and moving them shapes nothing again. A span that also sets `color` (or another glyph field) is a style boundary like any other span; its glyph measurements still come from the paragraph cache. Resolving the highlights to paint costs O(n log n) for n disjoint spans (O(n log n + n·k) when up to k spans overlap one byte).
- **Painted in the selection's line boxes.** Each piece covers the glyphs of its bytes from the top to the bottom of the line box a selection fills, so a highlight that crosses a soft wrap continues on the next line, and right-to-left text is covered where its glyphs are. The newline at the end of a paragraph is not highlighted.
- **Under the selection.** An active selection paints over highlights; glyphs paint over both. An IME preedit keeps its own decoration.
- **Overlaps.** Overlapping spans follow the usual rule: the later span's background wins over its range. A background with alpha 0 removes an earlier span's highlight from its range. A translucent background composites over the field or label fill.
- **Text colour.** A highlight does not change the text colour. Set `color` on the same span when the default text colour is not readable on the highlight; `dagda verify` reports `text_contrast` when it is not ([verify.md](verify.md)).
- **Not on curved text** (`App.text_paths`).

Driver `inspect` reports the resolved highlights of an element, after overrides, as committed UTF-8 byte ranges; `"color"` appears only where the text colour is explicit:

```json
"highlights":[{"start":21,"end":28,"text":"harbour","background":{"r":255,"g":150,"b":50,"a":255},"color":{"r":20,"g":20,"b":20,"a":255}}]
```

Elements whose spans set no background omit the key. [examples/find-highlights](../examples/find-highlights/) is a find bar that highlights every match in a read-only label and an unfocused editable field as the person types, with Next moving the current match while the search field keeps focus:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/find-highlights/tests/e2e_find_highlights.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/find-highlights/tests/e2e_find_highlights.py
```

## Storage lifetime

`App.styled_texts`, each entry's `spans` slice, and each entry's `paragraph_aligns` slice follow Dagda's slice-borrowing contract:

- `sdlhost.run` copies the top-level slice descriptor at startup and reads the backing arrays on the host thread during rebuilds.
- Keep the backing arrays valid until `sdlhost.run` returns, and mutate them only from the host-thread view or canvas builder.
- On each rebuild, the host validates and copies active spans and paragraph alignments into frame-owned storage (`Frame.styled_texts`). If allocation fails while resolving the table, `host_rebuild_frame` returns `false` through the normal failed-rebuild path.

## Invalid-range behavior

Invalid entries are ignored deterministically without crashing or partially styling a grapheme:

- A span is ignored if `start < 0`, `start >= end`, `end > len(text)`, `text` is invalid UTF-8, either `start` or `end` does not lie on a grapheme cluster boundary (for example splitting a decomposed sequence like `e` + `U+0301`), or no valid style field remains after dropping non-positive/non-finite `font_size` (a `background` alone is a valid style).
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
