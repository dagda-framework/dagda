# Font families

Issue #219. A run of text can name a font family, and a Label element can have a
default family that its runs inherit. One family resolution feeds every text
path: shaping, drawing, advance widths, caret stops, hit testing, selection,
soft wrapping, IME composition and its candidate position. Editable fields and
read-only labels (presentation) go through the same layout, so what you click is
what was measured.

```odin
spans := [?]dagda.Text_Style_Span{
	{start = 8, end = 14, style = {font_family = "DejaVu Sans"}}, // "credit"
}
styled := [?]dagda.Styled_Text_Entry{{id = CAPTION, spans = spans[:]}}
defaults := [?]sdlhost.Text_Family_Entry{{id = CAPTION, family = "DejaVu Serif"}}
fonts := [?]sdlhost.Font_Family{
	{name = "DejaVu Serif", regular = "fonts/DejaVuSerif.ttf", bold = "fonts/DejaVuSerif-Bold.ttf"},
	{name = "DejaVu Sans", regular = "fonts/DejaVuSans.ttf"},
}
app := sdlhost.App{
	// ...
	styled_texts  = styled[:],   // "Caption credit": "Caption " in Serif, "credit" in Sans
	text_families = defaults[:], // the caption's default family
	font_families = fonts[:],    // optional: families supplied as files
}
```

## The API

- **`dagda.Text_Style.font_family: Maybe(string)`** names the run's family. It
  is matched without regard to case, ignoring spaces around it. A span whose
  only field is a blank family is not a style and is dropped, like any other
  empty span.
- **`sdlhost.App.text_families: []Text_Family_Entry`** (`{id, family}`) gives a
  Label element a default family. A listed element uses the styled text layout
  even without spans. The first entry for an ID wins, and a blank family is no
  entry.
- **`sdlhost.App.font_families: []Font_Family`** registers families from font
  files: `name`, a required `regular` path, and optional `bold`, `italic` and
  `bold_italic` paths. Use it for fonts the app bundles, so that text looks the
  same on every machine.
- **`Typing_Style_Entry.style.font_family`** is the family of text about to be
  typed or composed at a collapsed caret:
  - `nil` inherits the surrounding run.
  - A name picks that family.
  - An explicitly empty or blank string asks for the element's default family,
    or the UI font when there is none. This is "Default" in a family dropdown.

All of these strings are borrowed like the tables that hold them. Keep them
valid until `sdlhost.run` returns, and refresh the entries in the host-thread
builder.

## How a family is chosen

For each run:

1. **No family** (`nil` or blank): the element's default family, or the UI font
   if the element has none.
2. **A named family** is looked up:
   1. among `App.font_families`;
   2. then, if it is not registered or its files cannot be opened, among the
      installed families (see [Platforms](#platforms)).
3. **A named family that is not found** uses the UI font directly, *not* the
   element's default family. An explicit choice that cannot be honoured does
   not turn into a different explicit choice.

Bold and italic pick the family's bold and italic faces. A face the family does
not have falls back to the family's regular face: Dagda never borrows the UI
font's bold for a serif run.

Glyph by glyph, the run's own face is tried first, then the family's regular
face, then the UI font with its bold and italic siblings, then the fallback
fonts. So a character the family cannot draw still appears: an Arabic or Hebrew
word in a DejaVu Serif run comes from the fallback chain.

## Platforms

| Platform | Registered families (`App.font_families`) | Installed families by name |
| --- | --- | --- |
| Linux | yes | yes, through fontconfig |
| macOS | yes | no: falls back to the UI font |
| Windows | yes | no: falls back to the UI font |

On Linux a name is looked up with fontconfig in regular, bold, italic and bold
italic:

- Only a font whose own family name is the one asked for counts. fontconfig's
  substitutes are refused, so an unavailable family falls back as described
  above instead of quietly becoming a different one.
- A face is a file *and* its index, so a collection (`.ttc`) with the regular
  face at index 0 and the bold at index 1 gives both.

The installed-family lookup is skipped in deterministic headless runs
(`--snap`/`--tree`). Those use the registered families only, so their PNGs stay
byte-identical across machines.

Lookups are cached:

- At most 255 families resolve per window.
- Up to 256 names that were not found are remembered separately, so they never
  use up the families' slots, and a later installed or registered family still
  resolves.

## Fallback and errors

- An unknown family, a file that cannot be opened, or a registered family
  without a usable regular face all fall back as described above.
- The public `font_*_styled` procedures and `font_draw_text_baseline` keep their
  `Font_Style_Face` signatures and mean the UI font in that style.

## Example and test

[examples/font-families](../examples/font-families/) registers DejaVu Serif and
DejaVu Sans from the vendored files in `tests/fonts/dejavu`
([licence](../LICENSES/DejaVu-Fonts.txt)). It shows:

- an editable mixed caption "Caption credit";
- the same caption, read-only;
- editable all-Serif and all-Sans references;
- a missing family next to no family.

`tests/e2e_font_families.py` drives the real window. It checks:

- **pixels:** each word against its reference, in the editable and the read-only
  caption;
- **caret:** the caret steps;
- **preedit:** composition widths at both ends of the caption;
- **click:** a click inside "credit";
- **typing:** typed text joining the Sans run;
- **missing family:** it paints exactly like the UI font.

```sh
./scripts/odin.sh build examples/font-families -collection:dagda=. -out:build/font-families
./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
SDL_VIDEODRIVER=dummy python3 examples/font-families/tests/e2e_font_families.py --no-build
SDL_VIDEODRIVER=offscreen python3 examples/font-families/tests/e2e_font_families.py --no-build
```

The unit tests are in `dagda/sdlhost/font_family_test.odin`.

## Consuming it from an app (VisiDeck)

VisiDeck stores an optional family on each character run and a default family
on the deck. Its adapter maps them like this:

```odin
// Each run's family, when it has one.
canvas_character :: proc(c: deck.Character, scale: f32, fonts: ^deck.Font_Table) -> dagda.Text_Style {
	s := deck.run_style(c.bits)
	if c.family != 0 { s.font_family = deck.font_name(fonts, c.family) }
	// size, colour ...
	return s
}

// The deck's default family, for every text element on the slide.
w.format.families[slot] = {id = id, family = deck.font_name(&w.doc.fonts, w.doc.fonts.default_family)}

app.text_families = w.format.families[:]

// "Default" chosen in the family dropdown at a collapsed caret:
// typing_style.font_family = "" (explicitly empty, not nil).
```
