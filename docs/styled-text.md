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

- **`dagda.Text_Style`**: optional (`Maybe`) `bold`, `italic`, `underline`, `font_size`, `color`, `font_family` (see [font-families.md](font-families.md)), `background` (a highlight, see [Highlights](#highlights-background-colour)), `strikethrough` (#342), `background_radius`, `background_padding` (#460, see [Rounded, padded backgrounds (mention chips)](#rounded-padded-backgrounds-mention-chips-460)), and `letter_spacing` (#323, see [Letter spacing](#letter-spacing-323)). Omitted (`nil`) fields inherit the field's default style. `font_size` is in logical points (canvas units for a canvas frame, scaled by the canvas transform; window points for a flow frame). `strikethrough = true` paints a 1-logical-pixel horizontal bar across the run's x-height in the run's colour, snapped to physical pixel edges at 1× and 2×.
- **`dagda.Text_Style_Span`**: applies `style` to committed UTF-8 byte range `[start, end)`. When multiple valid spans overlap, later spans override earlier spans field-by-field (only explicit non-`nil` fields override).
- **`dagda.Text_Paragraph_Align`**: sets horizontal alignment (`.Left`, `.Center`, `.Right`, `.Justify`, see [Justify, line spacing and paragraph spacing](#justify-line-spacing-and-paragraph-spacing-323)) for 0-based hard-break paragraph `paragraph`. Later valid entries for the same paragraph win.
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

## Inline links, mentions and image runs (#342)

Chat messages, rich documents and composers can declare interactive inline spans (`App.text_links`) and inline images (`App.inline_images`) on any `Label` element (read-only, selectable, or editable):

```odin
links := [?]dagda.Text_Link{
	{
		id          = MSG_ID,
		start       = 19,
		end         = 23,
		action_id   = LINK_DOCS_ID,
		role        = "msg.link.docs",
		kind        = .Link,
		style       = {color = dagda.Color{104, 184, 255, 255}, underline = true},
		hover_style = {color = dagda.Color{255, 224, 112, 255}, underline = true},
	},
	{
		id        = MSG_ID,
		start     = 33,
		end       = 39,
		action_id = MENTION_ALICE_ID,
		role      = "msg.mention.alice",
		kind      = .Entity,
		style     = {color = dagda.Color{130, 232, 168, 255}, bold = true, background = dagda.Color{32, 66, 52, 255}},
	},
}
inline_imgs := [?]dagda.Inline_Image{
	// Sized to line height (preserving aspect ratio) when width == 0 && height == 0,
	// or explicit logical points when width/height are provided.
	{id = MSG_ID, start = 40, end = 43, image_id = IMG_EMOJI_ID},
	{id = MSG_ID, start = 56, end = 59, image_id = IMG_BADGE_ID, width = 32, height = 18},
}

app := sdlhost.App{
	// ...
	text_links    = links[:],
	inline_images = inline_imgs[:],
	images        = images[:],
}
```

- **One handler, mouse, keyboard, accessibility and driver.** Clicking a link or mention, pressing `Enter` when focused via `Tab`, activating it through assistive technology, and calling driver `invoke <action_id> activate` (or `dagda invoke --id/--role/--text`) all call `App.handle(user_data, action_id, .Activate)`. Links on a disabled parent element are neither invokable nor focusable.
- **Hover and cursor.** Hovering a link or entity switches an `.Auto` cursor to the hand pointer (`"hand"`) and applies `hover_style` over `style`. `hover_style` is restricted to colour and decoration (`color`, `background`, `underline`, `strikethrough`); metric-changing fields (`bold`, `italic`, `font_size`, `font_family`) are ignored on hover so glyph layout and hit-testing always agree.
- **Selectable labels and editable fields.** On both selectable read-only labels (`App.selectable_text_targets`) and editable fields, a click without drag activates the link or entity (placing the caret beside an atomic entity without selecting it), while pressing and dragging (`>= 4` logical points) selects text without activating it. Copying keeps the visible link text, not any app-side URL. Inside a selection that overrides text ink, strikethrough follows the selected text colour.
- **Atomic entities in editable fields.** Spans with `kind = .Entity` (such as `@mentions` or `#channels`) and inline images act as a single atomic unit for caret movement (`Left`, `Right`, `Up`, `Down`, word moves, click placement) and deletion (`Backspace` / `Delete` removes the whole span in one keypress).
- **Inline image runs.** Each `dagda.Inline_Image` replaces a single-paragraph, grapheme-aligned range (typically `\uFFFC`, U+FFFC Object Replacement Character) with an image registered in `App.images`. The run sits on the line's baseline (bottom edge aligned with the baseline, raising the line's ascender when taller than the font ascender so it never overlaps the previous line), skips text decorations (`underline`, `strikethrough`), and wraps, hit-tests, selects, moves the caret, and deletes like a single character. Inline images paint through the same `#343` image path as element images, including `sampling = .Smooth` and `async = true` (using a declared size or neutral 1:1 square while pending and updating to the real decoded aspect ratio once decoded). If `width == 0 && height == 0`, it sizes to the font's ascender (the height of capital letters and most emoji), so an auto-sized image never makes its line taller than plain text, while preserving the source image's aspect ratio; if only one dimension is positive, the other is derived from the aspect ratio.
- **Missing images and alt text.** Give each `Inline_Image` an `alt` saying what it shows. When `image_id` names no image (pass `0` for one that did not load), or its image failed to decode, the host draws the bundled image icon in the run's text colour at 60% alpha in its place, instead of the font's empty box for U+FFFC, and `inspect`/`tree` report `"missing":true` with the `"alt"`. The run keeps its size rules, so the layout does not move when the image arrives.
- **Validation, ordering, and uniqueness.** Like `styled_texts`, entries are borrowed and validated on every rebuild. A `Text_Link` is ignored if its `id` is not a non-overlay, non-text-path `Label`, its `[start, end)` is invalid or not grapheme-aligned, its `action_id` collides with any element ID in the frame or an earlier valid link's `action_id`, or its byte range overlaps an earlier valid link on the same element. An `Inline_Image` is ignored if its range is invalid, crosses a `\n`, or overlaps a valid link or an earlier valid inline image on the same element. Both resolved tables are ordered by element declaration order and start byte offset.
- **Driver, CLI, permissions, and accessibility.** `inspect` and `tree` report `"links"` (with `id`, `role`, `kind`, `start`, `end`, `text`, primary `bounds`, per-line `rects`, and `actions:["activate"]` or `[]` when the parent is disabled) and `"inline_images"` (with `image_id`, `start`, `end`, `alt` when set, `missing` when there is no image to draw, `width`, `height`, `bounds`) on labels that have them, omitting both keys on all other elements. For a wrapped link, `"rects"` contains one rectangle per visual line and `"bounds"` is the first rect so clicking its centre always lands on link text. Driver `inspect <link-role>` reports the matching link object itself. The `dagda` CLI (`inspect`, `wait`, `invoke`, `input`) matches links and entities by `--id`, `--role`, and `--text`, aiming pointer inputs inside the link's first visible rect. `allowed_invoke_roles` checks the link's own `role`, falling back to the parent element's `role` when `link.role` is empty. `focus` reports focused links with `"element_kind":"link"`, and `focus-set` accepts a link's `action_id`. Links are exposed as child link nodes (`AXLink` on macOS, `ATSPI_ROLE_LINK` on Linux, `UIA_HyperlinkControlTypeId` on Windows) whose bounds use the link's first rect, with focus and press/invoke actions. Inline images with an `alt` are exposed as child image nodes of their label (`AXImage` on macOS, `ATSPI_ROLE_IMAGE` with the Image interface's description on Linux, `UIA_ImageControlTypeId` on Windows), named by the alt, at the image's bounds, and neither focusable nor pressable, so a screen reader announces the image where it sits in the text. The label's own text keeps U+FFFC, so caret and selection offsets are unchanged. An image without `alt` is treated as decorative and has no node.

See [examples/inline-links](../examples/inline-links/) for a runnable demo and acceptance test:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/inline-links/tests/e2e_inline_links.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/inline-links/tests/e2e_inline_links.py
```

## Rounded, padded backgrounds (mention chips, #460)

Two optional fields on `dagda.Text_Style` turn an inline link background (`Text_Link.style` / `Text_Link.hover_style`) or a highlight span (`Text_Style_Span.style`) into a rounded, padded chip — for example `@mention` and `#channel` pills in chat messages and composers:

- **`background_radius: Maybe(f32)`** — corner radius in logical points (clamped to half the chip's height and width; scaled to physical pixels with the canvas and display scale, anti-aliased like rounded buttons and fields).
- **`background_padding: Maybe(f32)`** — horizontal paint-only padding in logical points on each side of the background.

Negative or non-finite values are treated as omitted. When neither field is set, painting is unchanged (byte-identical to existing apps).

```odin
links := [?]dagda.Text_Link{
	{
		id          = MSG_ID,
		start       = 4,
		end         = 10,
		action_id   = MENTION_ALICE_ID,
		role        = "msg.mention.alice",
		kind        = .Entity,
		style       = {
			color              = dagda.Color{138, 226, 178, 255},
			bold               = true,
			background         = dagda.Color{32, 68, 54, 255},
			background_radius  = 4,
			background_padding = 3,
		},
		hover_style = {background = dagda.Color{44, 94, 74, 255}},
	},
}
```

- **Paint only.** Neither field affects layout, wrapping, glyph positions, hit-testing, caret stops, selection geometry, or `Resolved_Text_Link` bounds. Both fields are background-only, so `dagda.text_style_only_background` skips spans that set only background fields.
- **Vertical centring on the glyphs.** When either field is set, the chip centres vertically on the covered runs' ascender and descender on the shared baseline rather than on the line box.
- **One shape per line piece.** Contiguous spans of one link or highlight on a visual line (such as mixed font styles or bidirectional runs) are joined into a single rounded shape with no internal seams. A wrapped link or highlight gets one rounded shape on each visual line.
- **Hover and overrides.** `Text_Link.hover_style` inherits `background_radius` and `background_padding` from `Text_Link.style` and may override either. Overlapping `Text_Style_Span` highlights carry both fields through `dagda.text_highlights_resolve` with the usual later-span-wins rule.
- **Rounded editable fields.** Inside an editable field with `Field_Style.corner_radius`, rounded chips clip smoothly against the field's rounded inner boundary.
- **Driver output.** `inspect` includes `"background_radius"` and `"background_padding"` on each resolved `"highlights"` entry when set, omitting them when unset.

See [examples/mention-chips](../examples/mention-chips/) for a dark/light demo with read-only messages and a rounded editable composer:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/mention-chips/tests/e2e_mention_chips.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/mention-chips/tests/e2e_mention_chips.py
```

## Letter spacing (#323)

`Text_Style.letter_spacing` adds space after every grapheme cluster of a run, in logical points (scaled like `font_size`). A negative value tightens the text. It follows PowerPoint's character spacing and CSS `letter-spacing`:

- The space goes after each cluster, the run's last one included, so a spaced word keeps its spacing before the next run.
- A cluster's advance never goes below zero, however negative the value.
- Optional ligatures (`liga`, `clig`) are off in a spaced run, so `fi` or `ff` become separate letters with the spacing between them. Required shaping (Arabic joining, marks, Indic reordering) is unchanged.
- An explicit `0` is a setting: a later span with `letter_spacing = 0` removes an earlier span's spacing from its range. Non-finite values are treated as omitted.

The spacing is part of the layout, not paint: measuring (`measure_text`, `dagda verify`), soft wrapping, glyph positions, hit-testing, the caret, selection highlights, accessibility bounds of inline links and images, and IME composition all include it. Each cluster's extent takes its trailing gap, so a click in the gap after a letter lands on that letter's right half and a selection has no holes between letters. Text typed or composed takes the spacing of the text it continues (or the field's typing style), so a composition draws spaced exactly as it will commit. Hovering a link never changes spacing (`hover_style` ignores it like the other metric fields). Curved text (`App.text_paths`) spaces its glyphs along the path the same way.

```odin
spans := [?]dagda.Text_Style_Span{
	{start = 8, end = 12, style = {letter_spacing = 8}},                        // W A V E
	{start = 13, end = 21, style = {letter_spacing = -1, strikethrough = true}}, // tighter, struck
}
```

[examples/text-spacing](../examples/text-spacing/) shows spaced, tightened and struck runs in a label and an editable field:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-spacing/tests/e2e_text_spacing.py
```

## Justify, line spacing and paragraph spacing (#323)

Paragraph settings follow PowerPoint's, so an editor shows text the way a slide or PDF export draws it.

- **Justify** (`Label_H_Align.Justify`, in `Text_Paragraph_Align` or a label's `Label_Style.align`): every soft-wrapped line of the paragraph (`App.wrap_text_targets`) is stretched to the full text width by widening its spaces equally. The paragraph's last line, and a line with no space to widen (one long word), sit at the paragraph's start edge: left, or right in a right-to-left paragraph. Trailing spaces still hang past the edge, tabs and no-break spaces are never widened, and a line with tab stops is not justified. A text without wrapping has only last lines, so it draws as start-aligned.
- **`dagda.Paragraph_Spacing`** (in the separate `App.paragraph_spacings` table): per-paragraph `line_spacing`, `space_before` and `space_after`, keyed by element ID and 0-based paragraph index like `Paragraph_Indent`, so `Styled_Text_Entry` is unchanged.
  - `line_spacing` is a multiple of the line height (`1.0`, `1.15`, `1.5`, `2.0`, ...; `0` means single, other values clamp to 0.5–10). Each visual line of the paragraph, wrapped ones included, is that many line heights below the previous one. The extra space goes above the line's text, so a paragraph's first line moves down too; below 1 the lines overlap, but the text's first line never rises above the top of the text area.
  - `space_before` and `space_after` are logical points (scaled like `font_size`), added above the paragraph's first line and below its last. Space before the first paragraph and after the last are kept, as in PowerPoint.
  - Invalid entries (negative paragraph or values, non-finite values) are ignored; the later of two valid entries for the same paragraph wins. Ownership and stability follow `Paragraph_Indent`.

All of it is layout: wrapping, the caret, hit-testing, selection highlights, vertical caret movement, scrolling, IME composition, accessibility bounds of inline links and images, `measure_styled_text` (its new last parameter `spacings`) and `dagda verify` follow it. A widened space hit-tests and selects across its whole width: a click in its left half puts the caret before the space, in its right half after it. A click in the space above a line belongs to that line. Defaults (no `Justify`, no table entries) leave the layout exactly as before.

```odin
aligns := [?]dagda.Text_Paragraph_Align{{paragraph = 1, align = .Justify}}
spacings := [?]dagda.Paragraph_Spacing{
	{id = BODY_ID, paragraph = 0, space_after = 16},
	{id = BODY_ID, paragraph = 2, line_spacing = 2, space_before = 10},
}
app := sdlhost.App{
	// ...
	styled_texts       = styled[:], // {id = BODY_ID, paragraph_aligns = aligns[:]}
	wrap_text_targets  = wrap[:],
	paragraph_spacings = spacings[:],
}
```

[examples/paragraph-spacing](../examples/paragraph-spacing/) shows a justified paragraph, double spacing and space before and after in a label and an editable field:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/paragraph-spacing/tests/e2e_paragraph_spacing.py
```

## Vertical anchoring (#323)

Text in a box can sit at its top, middle or bottom, like a slide's text box anchoring:

- **Labels**: `Label_Style.valign` takes `.Top`, `.Middle` and, new last, `.Bottom`. A bottom-anchored block's last line ends at the same padding from the bottom edge that `.Top` keeps from the top, on the rich-text, multiline and single-line paths. A block taller than the label overflows above it and is clipped, as `.Middle` overflows both ways.
- **Editable fields**: `Field_Style.valign` (new last field; nil means `.Top`, today's layout) anchors the text block of a field laid out as rich text: one with an `App.styled_texts` entry (it may have no spans), wrapping, links, inline images, paragraph settings or a text family. `.Middle` centres the block between the top and bottom padding, and `.Bottom` sits it on the bottom padding, so the field's text grows upward as lines are added. Once the text is taller than the field it starts at the top and scrolls as before. A plain, non-wrapping field without rich text keeps `.Top`.

Drawing, the caret, hit-testing, selection highlights, IME composition, accessibility bounds of links and inline images, and `dagda verify` all use the anchored layout. Driver `inspect` and `tree` report `"valign":"bottom"` in a label's `"style"` and a field's `"field_style"`.

```odin
label_styles := [?]dagda.Label_Style_Entry{{id = CAPTION_ID, style = {valign = .Bottom}}}
field_styles := [?]dagda.Field_Style{{id = BODY_ID, valign = .Middle}}
```

[examples/text-anchoring](../examples/text-anchoring/) shows all three anchors for labels and editable fields:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-anchoring/tests/e2e_text_anchoring.py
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
- A `Text_Link` or `Inline_Image` on a masked field ([masked-fields.md](masked-fields.md)) is ignored, so a password field never exposes link roles, atomic mentions or image runs.

## Document styles vs. transient IME decorations

Document styles apply only to committed UTF-8 text. An active IME composition replaces the selected committed range visually with a single transient preedit run rendered with its own preedit background and IME underline; it never mutates or inherits document underlines or colours.

## Fixture and verification

See [examples/styled-text](../examples/styled-text/) for a two-paragraph fixture with mixed font sizes, Left/Right paragraph alignment, and a decomposed grapheme (`e` + `U+0301`) at a style boundary:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-text/tests/e2e_styled_text.py
```
