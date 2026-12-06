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
- Left and Right move visually by default.
- `App.text_caret_movement = .Logical` restores logical movement.
- Shift extends the selection in either mode.

## Building downstream

`vendor:kb_text_shape` needs its static library next to the pinned compiler.

- **Windows and macOS:** the pinned Odin archives ship it (`vendor/kb_text_shape/lib/kb_text_shape.lib` and `lib/darwin/kb_text_shape.a`). `scripts/setup-odin.ps1` and `scripts/setup-odin.sh` need no extra step.
- **Linux:** the archive has only the C source. `bash scripts/setup-odin.sh` builds `lib/kb_text_shape.a` with `vendor/kb_text_shape/src/build_unix.sh`. It does this on a fresh install and on an existing one, and needs `cc` and `ar`.

## Known limits

- **No automatic wrapping:** Dagda does not wrap lines yet. `shaped_break_lines` (UAX #14 opportunities, cluster-safe) and `shape_line_range` are the building blocks, tested but not wired to element layout.
- **Allocation failure:** shaping code checks every Odin allocation and falls back to unshaped layout on failure; a test fails each allocation in turn. The vendored kb_text_shape C code does not check all of its own allocations, e.g. `kbts_CreateShapeContext`.
