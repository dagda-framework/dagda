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

## Variable UI fonts

The UI font selected by `DAGDA_FONT`, Core Text or fontconfig uses the same
style lookup. Separate bold, italic and bold italic sibling files take
precedence. For a missing style, Dagda tries the variable font's named Bold,
Italic or Bold Italic instance. For bold italic it tries the italic sibling
first. Named styles must preserve the source’s non-weight coordinates.
Without a matching instance, Dagda requests weight 700 (clamped to the
font’s range) for bold and uses an available italic or slant axis for italic.
A variable font with bold and no italic uses upright bold for bold italic.
FreeType supplies the selected coordinates to the shaper so glyph widths
and caret positions follow the style.

## Platforms

A named family that is not registered is looked up among the installed fonts on
each supported desktop. A registered family of the same name still wins.

| Platform | Installed families come from |
| --- | --- |
| Linux | fontconfig, in regular, bold, italic and bold italic |
| macOS | Core Text: every available font descriptor |
| Windows | the Fonts registry key (machine and per user), each candidate file opened with FreeType |

On every platform only a face whose own family name is the one asked for
counts, compared without regard to case.

- fontconfig's and Core Text's "similar" substitutes are refused, so an
  unavailable family falls back as described above instead of quietly becoming
  a different one.
- Each style takes the face with that bold and italic trait whose weight and
  width are closest to normal (or bold). For example, Segoe UI Semibold does
  not stand in for Segoe UI Bold, and Helvetica Neue Light does not stand in
  for its Regular.
- A face is a file *and* its place in it. That place can be:
  - a collection face: a `.ttc` with the regular face at index 0 and the bold
    at index 1 gives both;
  - a variable font's named instance: Adwaita Sans Bold is instance 7 of one
    file, FreeType index `7 << 16`.

  How each platform finds those places:
  - **Linux:** fontconfig names the face index itself, named instances
    included.
  - **Windows:** every face of every candidate file is walked, and every named
    instance of each face. FreeType does not flag a named instance as bold or
    italic, so its style name decides, e.g. "Bold" or "SemiBold Italic".
  - **macOS:** the face (collection face or named instance) whose PostScript
    name is exactly the one Core Text reports is opened. A descriptor without
    a usable PostScript name is skipped, never guessed as face 0.
- A named instance is drawn *and* shaped at its axis coordinates: kb_text_shape
  gets the instance's coordinates with the font. Advances, kerning, caret
  stops and hit testing therefore match the outlines FreeType draws. This
  applies to every face the host opens, including a variable UI font, not only
  families.
  - Up to 64 axes are applied (real fonts have a handful). A font with more axes shapes at its default
    instance (advances then follow the default, while FreeType still draws the
    instance).
  - Apps cannot set axis values of their own (for example, wght 650); the host chooses the
    coordinates when resolving a style.

When the lookup runs:

- Windowed runs look up installed families.
- Deterministic headless runs (`--snap`/`--tree`) do not; they use the
  registered families only, so their PNGs stay byte-identical across machines.
- `DAGDA_FONT_SYSTEM=1` or `0` overrides either default, as it does for the UI
  font.

`test_font_family_installed_families_resolve` (`dagda/sdlhost/font_family_test.odin`)
runs natively in CI on each desktop with `DAGDA_REQUIRE_FAMILY_FONTS=1`. It
resolves two installed families by name with no registration:

| Platform | Families |
| --- | --- |
| Linux | Liberation Serif and Liberation Sans |
| macOS | Georgia and Helvetica Neue (a collection) |
| Windows | Times New Roman and Segoe UI |

For each it checks that the regular and bold faces belong to the family, that
the bold face is a different face, that the two families measure differently,
that an unknown name does not resolve, and that a registered mapping of the
same name wins. Without the variable, a missing family skips the test.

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
