# Shaped and bidirectional text

Dagda shapes every line it measures, paints, hit-tests or edits (#183).

## Shaping

- [kb_text_shape](https://github.com/JimmyLefevre/kb) (`vendor:kb_text_shape`) shapes the text: OpenType shaping, Arabic joining, marks and ligatures.
- FreeType rasterizes glyphs by glyph ID from the same font files.
- Fallback fonts (Arabic, CJK) load only when a line needs a character the primary font lacks.
- Without a parsed font, Dagda falls back to per-code-point measurement.

## One geometry for every path

Each line becomes a `Shaped_Line` of grapheme clusters with visual x extents. All of these read that one layout:

- painting;
- caret x;
- hit testing;
- selection highlight (one rectangle per visual span);
- preedit painting;
- the IME area given to the OS.

Details of the layout:

- A caret can only sit on a cluster boundary, so `e` + U+0301 is never split.
- A ligature's extent is divided between the clusters it covers.
- Styled (rich) text splits its style runs where the embedding level changes, and shapes each piece in its line's paragraph context.
- Pieces are placed in visual order, so bidi crosses style boundaries correctly.

## Soft wrap

Wrapping is opt-in per element. List the IDs of the Label elements whose text should wrap in `App.wrap_text_targets`:

```odin
wrap_ids := [1]dagda.Object_Id{NOTES_ID}
code := sdlhost.run({
	// ...
	text_edit             = {enabled = true, on_commit = commit},
	editable_text_targets = editable_ids[:],
	wrap_text_targets     = wrap_ids[:], // borrowed; keep the array valid until run returns
}, opts)
```

How a listed element wraps:

- **Where lines break:** each paragraph breaks into visual lines no wider than the element's text area, at UAX #14 opportunities. A break never falls inside a grapheme cluster or a ligature. A preedit is one unbreakable cluster.
- **Bidi:** levels are still resolved over the whole paragraph, and L1–L2 reordering is applied per visual line. An Arabic word that starts a continuation line stays right-to-left inside a left-to-right paragraph.
- **Text is unchanged:** byte offsets, paragraphs and commits stay the same. Painting, caret, selection, hit testing and Up/Down movement use the visual lines.
- **Caret at a soft break:** it sits at the start of the next line. A click right of a wrapped line stays on that line, before its trailing space.
- **Layout path:** a listed element uses the styled layout even without style spans. Styled elements wrap their runs, and a span that crosses a break becomes one run on each side.
- **Builder code:** it can ask `dagda.text_wraps(frame, id)`, which reads `Frame.wrap_text_targets`.
- **Unlisted elements (the default):** one line per paragraph, with horizontal scrolling.

`examples/shaped-text` has a wrapped mixed-script field (ID 3), and `tests/e2e_shaped_wrap.py` checks its layout, breaks, bidi, hit testing, movement and composition.

## IME area

The host gives SDL (`SDL_SetTextInputArea`) a rect and a cursor offset, from the same geometry used for painting. `ime.x + cursor` is always the caret's x.

- **Windows, X11, Wayland and others:** the rect is the field (single-line) or the caret's line band across the field (multiline), and the cursor offset places the caret.
- **macOS (the `cocoa` video driver):**
  - SDL 3.4's Cocoa backend answers `firstRectForCharacterRange` with the rect itself and ignores the cursor offset, so Kotoeri opens its candidate panel at the rect's left edge. A field-wide rect put it at the field's left edge.
  - The host therefore sets a narrow rect on the caret's line band. It starts at the clause the input method selected (SDL `TEXT_EDITING` start/length) and spans that clause. With no selection, a 1-point rect sits at the caret.
  - In styled and wrapped fields, the clause is measured as painted, on the visual line holding the preedit, across every bidi piece of a mixed-direction preedit.
- **Verified with Kotoeri on hosted macOS 15** (plain field): the panel opens at the clause, within 3.3 points of its start; with the field-wide rect it opened 133 points to the left. For styled and wrapped fields on macOS, the clause rect has unit-test coverage only.

## Bidirectional text

`dagda/bidi.odin` implements the Unicode Bidirectional Algorithm (UAX #9):

- **Explicit embeddings, overrides and isolates:** rules X1–X10.
- **Weak and neutral types:** W1–W7, plus N0 bracket pairs and N1–N2.
- **Implicit levels:** I1–I2.
- **Per-line reordering:** L1–L2.

How levels are applied:

- A hard line is a paragraph; with `.Auto` its direction comes from its first strong character.
- `shape_line_range` lays out part of a paragraph with the paragraph's levels, so a wrapped continuation keeps its context.

Data and tests:

- The tables come from UCD 17.0.0 via `scripts/gen_bidi_tables.py`, with inputs pinned by sha256.
- The full `BidiCharacterTest.txt` and `BidiTest.txt` files pass (`tests/bidi-conformance`, with `DAGDA_UCD_DIR`). A committed sample always runs.
- The Unicode data is under the Unicode License v3: `LICENSES/Unicode-3.0.txt` must accompany distributions.

## Caret movement

- At a direction boundary one logical offset has two visual positions. `Caret_Affinity` records which one the caret is at.
- Left and Right move visually by default, one caret stop at a time:
  - **Plain fields:** on the hard line's shaped layout.
  - **Styled and wrapped fields:** on the painted visual line, the same layout used for drawing, caret and hit testing.
  - **At a visual line's edge:** the caret continues on the line that comes logically next in that direction (the next line for Right in a left-to-right paragraph, the previous one in a right-to-left paragraph), entering at that line's opposite edge. A sweep therefore reaches every offset of a mixed-direction paragraph in both directions.
  - **No memory for the layout:** the caret moves logically instead.
- Without Shift, a selection collapses to its visually left or right end.
- While a composition is active, arrows are left to the input method.
- `App.text_caret_movement = .Logical` restores logical movement.
- Shift extends the selection in either mode.

## Building downstream

`vendor:kb_text_shape` needs its static library next to the pinned compiler.

- **Windows and macOS:** the pinned Odin archives ship it (`vendor/kb_text_shape/lib/kb_text_shape.lib` and `lib/darwin/kb_text_shape.a`). `scripts/setup-odin.ps1` and `scripts/setup-odin.sh` need no extra step.
- **Linux:** the archive has only the C source. `bash scripts/setup-odin.sh` builds `lib/kb_text_shape.a` with `vendor/kb_text_shape/src/build_unix.sh`. It does this on a fresh install and on an existing one, and needs `cc` and `ar`.

## Known limits

- **Wrapping is opt-in:** only elements listed in `App.wrap_text_targets` wrap. Other fields, multiline ones included, keep one visual line per paragraph.
- **Home/End** go to the hard line's ends, not the visual line's, in wrapped fields.
- **Native IME on a wrapped continuation line:** verified with the Microsoft Japanese IME on Windows 11: 日本語 and undo in the fixture's wrapped field (ID 3), at `d97b66c`. On macOS, the Cocoa clause rect on a continuation line has unit-test coverage only.
- **Allocation failure:** shaping code checks every Odin allocation and falls back to unshaped layout on failure; a test fails each allocation in turn. The vendored kb_text_shape C code does not check all of its own allocations, e.g. `kbts_CreateShapeContext`.
