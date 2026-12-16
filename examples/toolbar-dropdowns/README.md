# Toolbar dropdowns

Dropdowns (combo boxes) on a toolbar, for issue #129. See [docs/dropdowns.md](../../docs/dropdowns.md).

- **Size:** a `.List` dropdown on a button, with sizes 8–96. 96 is listed but disabled.
- **Zoom:** an `.Editable` dropdown on a single-line field.
  - Pick a preset, or type a whole number from 10 to 400 and press Enter. The value is normalised to `N%`; anything else is refused.
  - Escape restores the current zoom.
- **Lock:** disables or enables Size.
- **Toolbar presses** keep the document's text focus, caret and selection.

```sh
./scripts/odin.sh run examples/toolbar-dropdowns -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
```

The example prints `READY`, then one line per callback: `CHOOSE`, `TEXT … accepted|refused`, `REVERT`, `ACTIVATE` and `COMMIT`.

The pixel test checks the Size digits beside the chevron and the Bold capital against the centre of each button. See the [before and after toolbar captures](../../docs/upgrading.md#v0190-single-line-text-centres-on-capital-height-398).
